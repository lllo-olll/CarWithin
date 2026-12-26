#!/usr/bin/env python3
"""LS6 bridge server (Python 3 standard library only).

Public surface (intended to sit behind nginx + HTTPS):
    POST /ls6/v1/poll   legacy [String: Int] request/reply.
                        Auth: Bearer fixed password OR one-time ticket.
    POST /ls6/v2/poll   JSON request/reply (see README.md).
                        Auth: Bearer fixed password only.
    Everything else on the public port returns 404.

Admin surface (loopback only, never proxied by nginx):
    GET|POST /admin/status
    POST     /admin/set_params    {"params": {...}}   (merged; null deletes)
    POST     /admin/action        {"op": <int>, "args": {...}}
    GET|POST /admin/log
    POST     /admin/ticket        {"ttl_seconds": 300} (optional)
    POST     /admin/reset_params

The fixed password itself is never stored. Only its SHA-256 hex digest is
configured, via LS6_BRIDGE_PASSWORD_SHA256 or LS6_BRIDGE_PASSWORD_FILE
(a file containing the hex digest, expected mode 0600).
"""

from __future__ import annotations

import hashlib
import hmac
import ipaddress
import json
import logging
import os
import secrets
import stat
import threading
import time
from collections import deque
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LOG = logging.getLogger("ls6-bridge")

MAX_BODY_BYTES = 256 * 1024
MAX_EVENTS = 500
MAX_LOG_LINES = 500
MAX_LOG_LINE_CHARS = 2000
DEFAULT_TICKET_TTL_SECONDS = 300
MAX_TICKET_TTL_SECONDS = 24 * 3600

LOOPBACK_HOSTS = {"127.0.0.1", "::1", "localhost"}


def _is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _iso(ts: float | None) -> str | None:
    if ts is None:
        return None
    return datetime.fromtimestamp(ts, tz=timezone.utc).isoformat()


def _normalise_hash(raw: str | None) -> str | None:
    """Return a lowercase SHA-256 hex digest, or None if absent/invalid."""
    if not raw:
        return None
    text = raw.strip().lower()
    if text.startswith("sha256:"):
        text = text[len("sha256:"):].strip()
    # Tolerate `sha256sum` output format: "<hash>  <filename>".
    text = text.split()[0] if text.split() else ""
    if len(text) == 64 and all(c in "0123456789abcdef" for c in text):
        return text
    return None


class BridgeState:
    """Thread-safe in-memory state with optional JSON-file persistence."""

    def __init__(
        self,
        password_sha256: str | None = None,
        password_file: str | None = None,
        state_file: str | None = None,
        ticket_ttl_seconds: int = DEFAULT_TICKET_TTL_SECONDS,
    ) -> None:
        self._lock = threading.Lock()
        self._password_sha256_env = password_sha256
        self._password_file = password_file
        self._state_file = state_file
        self.ticket_ttl_seconds = ticket_ttl_seconds

        self.params: dict = {}
        self.params_version: int = 0
        self.queue: list[dict] = []  # [{"id": int, "op": int, "args": dict}]
        self.next_id: int = 1

        self.last_seen_at: float | None = None
        self.last_state: dict = {}
        self.last_step: dict = {}
        self.last_stuck: dict = {}
        self.client_params_version: int | None = None
        self.client_params: dict = {}
        self.events: deque = deque(maxlen=MAX_EVENTS)
        self.log_tail: deque = deque(maxlen=MAX_LOG_LINES)

        # ticket sha256 hex -> expiry epoch seconds. Plaintext never stored.
        self._tickets: dict[str, float] = {}

        self._load_state()
        if not self.password_configured():
            LOG.warning(
                "fixed password not configured "
                "(set LS6_BRIDGE_PASSWORD_SHA256 or LS6_BRIDGE_PASSWORD_FILE); "
                "/ls6/v2/poll will be rejected"
            )

    # ------------------------------------------------------------------ auth
    def _expected_password_hash(self) -> str | None:
        if self._password_file:
            try:
                path = Path(self._password_file)
                mode = stat.S_IMODE(path.stat().st_mode)
                if mode & 0o077:
                    LOG.warning(
                        "password file %s has mode %o; expected 600",
                        self._password_file, mode,
                    )
                digest = _normalise_hash(path.read_text(encoding="utf-8"))
                if digest is None:
                    LOG.warning(
                        "password file %s does not contain a SHA-256 hex digest",
                        self._password_file,
                    )
                return digest
            except OSError as exc:
                LOG.warning("cannot read password file %s: %s",
                            self._password_file, exc)
                return None
        digest = _normalise_hash(self._password_sha256_env)
        if self._password_sha256_env and digest is None:
            LOG.warning("LS6_BRIDGE_PASSWORD_SHA256 is not a SHA-256 hex digest")
        return digest

    def password_configured(self) -> bool:
        return self._expected_password_hash() is not None

    def verify_password(self, token: str | None) -> bool:
        if not token:
            return False
        expected = self._expected_password_hash()
        if expected is None:
            return False
        candidate = hashlib.sha256(token.encode("utf-8")).hexdigest()
        return hmac.compare_digest(candidate, expected)

    def create_ticket(self, ttl_seconds: int | None = None) -> dict:
        ttl = self.ticket_ttl_seconds if ttl_seconds is None else ttl_seconds
        ttl = max(1, min(int(ttl), MAX_TICKET_TTL_SECONDS))
        ticket = secrets.token_hex(16)  # 32 hex characters
        expires_at = time.time() + ttl
        with self._lock:
            self._prune_tickets_locked()
            self._tickets[hashlib.sha256(ticket.encode()).hexdigest()] = expires_at
        return {"ticket": ticket, "ttl_seconds": ttl,
                "expires_at": _iso(expires_at)}

    def _prune_tickets_locked(self) -> None:
        now = time.time()
        self._tickets = {k: v for k, v in self._tickets.items() if v > now}

    def consume_ticket(self, token: str | None) -> bool:
        """Single-use: a valid ticket is removed whether or not it expired."""
        if not token:
            return False
        digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
        with self._lock:
            expires_at = self._tickets.pop(digest, None)
        return expires_at is not None and expires_at > time.time()

    # ----------------------------------------------------------- persistence
    def _load_state(self) -> None:
        if not self._state_file:
            return
        try:
            data = json.loads(Path(self._state_file).read_text(encoding="utf-8"))
        except FileNotFoundError:
            return
        except (OSError, ValueError) as exc:
            LOG.warning("cannot load state file %s: %s", self._state_file, exc)
            return
        if not isinstance(data, dict):
            LOG.warning("state file %s is not a JSON object; ignoring",
                        self._state_file)
            return
        if isinstance(data.get("params"), dict):
            self.params = data["params"]
        if _is_int(data.get("paramsVersion")):
            self.params_version = data["paramsVersion"]
        if _is_int(data.get("nextId")) and data["nextId"] >= 1:
            self.next_id = data["nextId"]
        if isinstance(data.get("queue"), list):
            self.queue = [
                item for item in data["queue"]
                if isinstance(item, dict) and _is_int(item.get("id"))
                and _is_int(item.get("op"))
                and isinstance(item.get("args", {}), dict)
            ]
            for item in self.queue:
                item.setdefault("args", {})
                self.next_id = max(self.next_id, item["id"] + 1)

    def _save_state_locked(self) -> None:
        if not self._state_file:
            return
        payload = {
            "params": self.params,
            "paramsVersion": self.params_version,
            "nextId": self.next_id,
            "queue": self.queue,
        }
        path = Path(self._state_file)
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_name(path.name + ".tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                os.write(fd, json.dumps(payload, ensure_ascii=False).encode())
            finally:
                os.close(fd)
            os.replace(tmp, path)
            os.chmod(path, 0o600)
        except OSError as exc:
            LOG.warning("cannot save state file %s: %s", self._state_file, exc)

    # --------------------------------------------------------------- polling
    def _apply_ack_locked(self, ack: int) -> None:
        before = len(self.queue)
        while self.queue and self.queue[0]["id"] <= ack:
            self.queue.pop(0)
        if len(self.queue) != before:
            self._save_state_locked()

    def _head_locked(self) -> dict:
        if self.queue:
            head = self.queue[0]
            return {"id": head["id"], "op": head["op"], "args": head["args"]}
        return {"id": 0, "op": 0, "args": {}}  # heartbeat

    def poll_v2(self, body: dict) -> dict:
        """Validate and apply a v2 poll body. Raises ValueError if malformed."""
        ack = body.get("ack", 0)
        state = body.get("state", {})
        client_version = body.get("paramsVersion", 0)
        client_params = body.get("params", {})
        events = body.get("events", [])
        step = body.get("step", {})
        if not isinstance(step, dict):
            raise ValueError("step must be an object")
        stuck = body.get("stuck", {})
        if not isinstance(stuck, dict):
            raise ValueError("stuck must be an object")
        log_tail = body.get("logTail", [])
        if not _is_int(ack) or ack < 0:
            raise ValueError("ack must be a non-negative integer")
        if not isinstance(state, dict):
            raise ValueError("state must be an object")
        if not _is_int(client_version) or client_version < 0:
            raise ValueError("paramsVersion must be a non-negative integer")
        if not isinstance(client_params, dict):
            raise ValueError("params must be an object")
        if not isinstance(events, list):
            raise ValueError("events must be an array")
        if isinstance(log_tail, str):
            log_lines = log_tail.splitlines()
        elif isinstance(log_tail, list) and all(
                isinstance(line, str) for line in log_tail):
            log_lines = log_tail
        else:
            raise ValueError("logTail must be a string or an array of strings")

        now = time.time()
        with self._lock:
            self.last_seen_at = now
            self.last_state = state
            self.last_step = step
            self.last_stuck = stuck
            self.client_params_version = client_version
            self.client_params = client_params
            for event in events:
                self.events.append({"receivedAt": _iso(now), "event": event})
            for line in log_lines:
                self.log_tail.append(line[:MAX_LOG_LINE_CHARS])
            self._apply_ack_locked(ack)
            command = self._head_locked()
            return {
                "id": command["id"],
                "op": command["op"],
                "args": command["args"],
                # Full params are always sent; the App applies them when
                # paramsVersion is newer than what it has stored.
                "params": dict(self.params),
                "paramsVersion": self.params_version,
            }

    def poll_v1(self, body: dict) -> dict:
        """Legacy [String: Int] poll. Raises ValueError if malformed."""
        if not all(isinstance(k, str) and _is_int(v) for k, v in body.items()):
            raise ValueError("v1 body must be an object of string -> integer")
        with self._lock:
            self.last_seen_at = time.time()
            self.last_state = {"v1": dict(body)}
            self._apply_ack_locked(body.get("ack", 0))
            command = self._head_locked()
            reply = {"id": command["id"], "op": command["op"]}
            # v1 can only carry integer args; non-integer args need v2.
            for key, value in command["args"].items():
                if key not in reply and key != "paramsVersion" and _is_int(value):
                    reply[key] = value
            reply["paramsVersion"] = self.params_version
            return reply

    # ----------------------------------------------------------------- admin
    def status(self) -> dict:
        with self._lock:
            self._prune_tickets_locked()
            age = (None if self.last_seen_at is None
                   else round(time.time() - self.last_seen_at, 3))
            return {
                "ok": True,
                "lastSeenAt": _iso(self.last_seen_at),
                "lastSeenAgeSeconds": age,
                "state": self.last_state,
                "step": self.last_step,
                "stuck": self.last_stuck,
                "clientParamsVersion": self.client_params_version,
                "clientParams": self.client_params,
                "params": dict(self.params),
                "paramsVersion": self.params_version,
                "queue": [dict(item) for item in self.queue],
                "queueLength": len(self.queue),
                "nextId": self.next_id,
                "passwordConfigured": self.password_configured(),
                "activeTickets": len(self._tickets),
            }

    def set_params(self, new_params: dict) -> dict:
        if not isinstance(new_params, dict):
            raise ValueError("params must be an object")
        with self._lock:
            for key, value in new_params.items():
                if value is None:
                    self.params.pop(key, None)
                else:
                    self.params[key] = value
            self.params_version += 1
            self._save_state_locked()
            return {"ok": True, "params": dict(self.params),
                    "paramsVersion": self.params_version}

    def reset_params(self) -> dict:
        with self._lock:
            self.params = {}
            self.params_version += 1
            self._save_state_locked()
            return {"ok": True, "params": {}, "paramsVersion": self.params_version}

    NAMED_OPS = {"advance": 12, "refresh": 13, "retry": 14,
                 "skip": 15, "rescan": 16}

    def enqueue_action(self, op, args) -> dict:
        if isinstance(op, str) and op in self.NAMED_OPS:
            op = self.NAMED_OPS[op]
        if not _is_int(op) or op <= 0:
            raise ValueError("op must be a positive integer (0 is heartbeat)")
        if args is None:
            args = {}
        if not isinstance(args, dict):
            raise ValueError("args must be an object")
        with self._lock:
            command = {"id": self.next_id, "op": op, "args": args}
            self.next_id += 1
            self.queue.append(command)
            self._save_state_locked()
            return {"ok": True, **command, "queueLength": len(self.queue)}

    def log_snapshot(self) -> dict:
        with self._lock:
            return {"ok": True, "events": list(self.events),
                    "logTail": list(self.log_tail)}


# --------------------------------------------------------------------- HTTP
class _BaseHandler(BaseHTTPRequestHandler):
    server_version = "ls6-bridge"
    sys_version = ""

    @property
    def state(self) -> BridgeState:
        return self.server.bridge_state  # type: ignore[attr-defined]

    def log_message(self, fmt, *args):  # keep tokens/paths out of stderr spam
        LOG.debug("%s %s", self.command, self.path)

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _read_json_body(self) -> dict:
        length = self.headers.get("Content-Length")
        if length is None:
            return {}
        try:
            size = int(length)
        except ValueError:
            raise ValueError("invalid Content-Length")
        if size < 0 or size > MAX_BODY_BYTES:
            raise OverflowError("body too large")
        raw = self.rfile.read(size) if size else b""
        if not raw:
            return {}
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("body must be a JSON object")
        return data

    def _bearer_token(self) -> str | None:
        header = self.headers.get("Authorization", "")
        scheme, _, token = header.partition(" ")
        if scheme.lower() != "bearer" or not token.strip():
            return None
        return token.strip()

    def _handle(self) -> None:
        try:
            self.route()
        except OverflowError:
            self._send_json(413, {"error": "body_too_large"})
        except (ValueError, UnicodeDecodeError):
            self._send_json(400, {"error": "bad_request"})
        except BrokenPipeError:
            pass
        except Exception:  # pragma: no cover - defensive
            LOG.exception("unhandled error for %s %s", self.command, self.path)
            try:
                self._send_json(500, {"error": "internal_error"})
            except Exception:
                pass

    def route(self) -> None:  # overridden
        self._send_json(404, {"error": "not_found"})

    do_GET = _handle
    do_POST = _handle
    do_PUT = _handle
    do_PATCH = _handle
    do_DELETE = _handle
    do_HEAD = _handle
    do_OPTIONS = _handle


class PublicHandler(_BaseHandler):
    """Only the two poll endpoints exist here; everything else is 404."""

    def route(self) -> None:
        path = self.path.split("?", 1)[0]
        if self.command != "POST" or path not in ("/ls6/v1/poll", "/ls6/v2/poll"):
            self._send_json(404, {"error": "not_found"})
            return
        body = self._read_json_body()
        token = self._bearer_token()

        if path == "/ls6/v2/poll":
            if not self.state.password_configured():
                LOG.warning("rejecting /ls6/v2/poll: fixed password not configured")
                self._send_json(503, {"error": "password_not_configured"})
                return
            if not self.state.verify_password(token):
                self._send_json(401, {"error": "unauthorized"})
                return
            self._send_json(200, self.state.poll_v2(body))
            return

        # v1: fixed password, or a one-time ticket (consumed on use).
        if not (self.state.verify_password(token)
                or self.state.consume_ticket(token)):
            self._send_json(401, {"error": "unauthorized"})
            return
        self._send_json(200, self.state.poll_v1(body))


class AdminHandler(_BaseHandler):
    """Loopback-only control plane. Never expose via nginx or a firewall rule."""

    def route(self) -> None:
        client_ip = self.client_address[0]
        try:
            is_loopback = ipaddress.ip_address(client_ip).is_loopback
        except ValueError:
            is_loopback = client_ip in LOOPBACK_HOSTS
        if not is_loopback:
            self._send_json(404, {"error": "not_found"})
            return

        path = self.path.split("?", 1)[0]
        if path == "/admin/status" and self.command in ("GET", "POST"):
            if self.command == "POST":
                self._read_json_body()
            self._send_json(200, self.state.status())
        elif path == "/admin/log" and self.command in ("GET", "POST"):
            if self.command == "POST":
                self._read_json_body()
            self._send_json(200, self.state.log_snapshot())
        elif path == "/admin/set_params" and self.command == "POST":
            body = self._read_json_body()
            params = body["params"] if isinstance(body.get("params"), dict) else body
            self._send_json(200, self.state.set_params(params))
        elif path == "/admin/action" and self.command == "POST":
            body = self._read_json_body()
            self._send_json(200, self.state.enqueue_action(
                body.get("op"), body.get("args", {})))
        elif path == "/admin/ticket" and self.command == "POST":
            body = self._read_json_body()
            ttl = body.get("ttl_seconds", body.get("ttlSeconds"))
            if ttl is not None and not _is_int(ttl):
                raise ValueError("ttl_seconds must be an integer")
            self._send_json(200, {"ok": True, **self.state.create_ticket(ttl)})
        elif path == "/admin/reset_params" and self.command == "POST":
            self._read_json_body()
            self._send_json(200, self.state.reset_params())
        else:
            self._send_json(404, {"error": "not_found"})


class _Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def make_servers(state: BridgeState,
                 public_addr=("127.0.0.1", 18764),
                 admin_addr=("127.0.0.1", 18765)):
    if admin_addr[0] not in LOOPBACK_HOSTS:
        raise ValueError(
            f"admin host must be loopback (127.0.0.1/::1/localhost), "
            f"got {admin_addr[0]!r}")
    public = _Server(public_addr, PublicHandler)
    public.bridge_state = state  # type: ignore[attr-defined]
    try:
        admin = _Server(admin_addr, AdminHandler)
    except Exception:
        public.server_close()
        raise
    admin.bridge_state = state  # type: ignore[attr-defined]
    return public, admin


def state_from_env() -> BridgeState:
    ttl_raw = os.environ.get("LS6_BRIDGE_TICKET_TTL_SECONDS", "")
    try:
        ttl = int(ttl_raw) if ttl_raw else DEFAULT_TICKET_TTL_SECONDS
    except ValueError:
        LOG.warning("invalid LS6_BRIDGE_TICKET_TTL_SECONDS=%r; using %d",
                    ttl_raw, DEFAULT_TICKET_TTL_SECONDS)
        ttl = DEFAULT_TICKET_TTL_SECONDS
    return BridgeState(
        password_sha256=os.environ.get("LS6_BRIDGE_PASSWORD_SHA256") or None,
        password_file=os.environ.get("LS6_BRIDGE_PASSWORD_FILE") or None,
        state_file=os.environ.get("LS6_BRIDGE_STATE_FILE") or None,
        ticket_ttl_seconds=ttl,
    )


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("LS6_BRIDGE_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    public_addr = (os.environ.get("LS6_BRIDGE_HOST", "127.0.0.1"),
                   int(os.environ.get("LS6_BRIDGE_PORT", "18764")))
    admin_addr = (os.environ.get("LS6_BRIDGE_ADMIN_HOST", "127.0.0.1"),
                  int(os.environ.get("LS6_BRIDGE_ADMIN_PORT", "18765")))
    state = state_from_env()
    public, admin = make_servers(state, public_addr, admin_addr)
    admin_thread = threading.Thread(
        target=admin.serve_forever, name="ls6-bridge-admin", daemon=True)
    admin_thread.start()
    LOG.info("public poll listening on %s:%d (POST /ls6/v1/poll, /ls6/v2/poll)",
             *public.server_address[:2])
    LOG.info("admin listening on %s:%d (loopback only)",
             *admin.server_address[:2])
    try:
        public.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        admin.shutdown()
        public.server_close()
        admin.server_close()


if __name__ == "__main__":
    main()

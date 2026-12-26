#!/usr/bin/env python3
"""Tests for bridge.py. Standard library only.

Run from this directory:  python3 -m unittest test_bridge -v
The password below is a test-only fixture, not a real credential.
"""

import hashlib
import http.client
import json
import os
import tempfile
import threading
import unittest

import bridge

TEST_PASSWORD = "test-only-password-not-a-real-secret"
TEST_PASSWORD_SHA256 = hashlib.sha256(TEST_PASSWORD.encode()).hexdigest()


class BridgeTestCase(unittest.TestCase):
    def setUp(self):
        self.state = bridge.BridgeState(password_sha256=TEST_PASSWORD_SHA256)
        self.public, self.admin = bridge.make_servers(
            self.state, ("127.0.0.1", 0), ("127.0.0.1", 0))
        self.public_port = self.public.server_address[1]
        self.admin_port = self.admin.server_address[1]
        for server in (self.public, self.admin):
            threading.Thread(target=lambda s=server: s.serve_forever(poll_interval=0.05), daemon=True).start()

    def tearDown(self):
        for server in (self.public, self.admin):
            server.shutdown()
            server.server_close()

    def request(self, port, method, path, body=None, token=None):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        headers = {"Content-Type": "application/json"}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        conn.request(method, path,
                     body=json.dumps(body) if body is not None else None,
                     headers=headers)
        response = conn.getresponse()
        raw = response.read()
        conn.close()
        return response.status, json.loads(raw) if raw else {}

    def poll_v2(self, body=None, token=TEST_PASSWORD):
        return self.request(self.public_port, "POST", "/ls6/v2/poll",
                            body or {}, token=token)

    def poll_v1(self, body=None, token=TEST_PASSWORD):
        return self.request(self.public_port, "POST", "/ls6/v1/poll",
                            body or {}, token=token)

    def admin_post(self, path, body=None):
        return self.request(self.admin_port, "POST", path, body or {})


class TestPassword(BridgeTestCase):
    def test_verify_password(self):
        self.assertTrue(self.state.verify_password(TEST_PASSWORD))
        self.assertFalse(self.state.verify_password("wrong"))
        self.assertFalse(self.state.verify_password(""))
        self.assertFalse(self.state.verify_password(None))
        # The hash itself is not accepted as the password.
        self.assertFalse(self.state.verify_password(TEST_PASSWORD_SHA256))

    def test_v2_rejects_wrong_or_missing_password(self):
        self.assertEqual(self.poll_v2(token="wrong")[0], 401)
        status, _ = self.request(self.public_port, "POST", "/ls6/v2/poll", {})
        self.assertEqual(status, 401)

    def test_v2_rejected_when_password_not_configured(self):
        state = bridge.BridgeState()  # no password configured
        public, admin = bridge.make_servers(
            state, ("127.0.0.1", 0), ("127.0.0.1", 0))
        for server in (public, admin):
            threading.Thread(target=lambda s=server: s.serve_forever(poll_interval=0.05), daemon=True).start()
        try:
            with self.assertLogs("ls6-bridge", level="WARNING"):
                status, body = self.request(
                    public.server_address[1], "POST", "/ls6/v2/poll", {},
                    token="anything")
            self.assertEqual(status, 503)
            self.assertEqual(body["error"], "password_not_configured")
        finally:
            for server in (public, admin):
                server.shutdown()
                server.server_close()

    def test_password_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "password.sha256")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(TEST_PASSWORD_SHA256 + "\n")
            os.chmod(path, 0o600)
            state = bridge.BridgeState(password_file=path)
            self.assertTrue(state.password_configured())
            self.assertTrue(state.verify_password(TEST_PASSWORD))
            self.assertFalse(state.verify_password("wrong"))


class TestPollV2(BridgeTestCase):
    def test_heartbeat_and_state_reporting(self):
        status, reply = self.poll_v2({
            "ack": 0,
            "state": {"carplay": "connected"},
            "paramsVersion": 0,
            "params": {},
            "events": [{"type": "boot"}],
            "logTail": ["line one", "line two"],
        })
        self.assertEqual(status, 200)
        self.assertEqual(reply, {"id": 0, "op": 0, "args": {},
                                 "params": {}, "paramsVersion": 0})

        status, admin_status = self.admin_post("/admin/status")
        self.assertEqual(status, 200)
        self.assertEqual(admin_status["state"], {"carplay": "connected"})
        self.assertIsNotNone(admin_status["lastSeenAt"])
        self.assertTrue(admin_status["passwordConfigured"])

        status, log = self.admin_post("/admin/log")
        self.assertEqual(status, 200)
        self.assertEqual(log["events"][0]["event"], {"type": "boot"})
        self.assertEqual(log["logTail"], ["line one", "line two"])

    def test_log_tail_as_string(self):
        status, _ = self.poll_v2({"logTail": "a\nb\n"})
        self.assertEqual(status, 200)
        _, log = self.admin_post("/admin/log")
        self.assertEqual(log["logTail"], ["a", "b"])

    def test_malformed_v2_body_is_400(self):
        self.assertEqual(self.poll_v2({"ack": "soon"})[0], 400)
        self.assertEqual(self.poll_v2({"state": [1, 2]})[0], 400)
        self.assertEqual(self.poll_v2({"events": "boot"})[0], 400)


class TestPollV1(BridgeTestCase):
    def test_v1_with_fixed_password_returns_int_dict(self):
        status, reply = self.poll_v1({"ack": 0})
        self.assertEqual(status, 200)
        self.assertEqual(reply, {"id": 0, "op": 0, "paramsVersion": 0})
        self.assertTrue(all(isinstance(v, int) for v in reply.values()))

    def test_v1_with_one_time_ticket(self):
        status, created = self.admin_post("/admin/ticket", {"ttl_seconds": 60})
        self.assertEqual(status, 200)
        ticket = created["ticket"]
        self.assertEqual(len(ticket), 32)

        status, reply = self.poll_v1({"ack": 0}, token=ticket)
        self.assertEqual(status, 200)
        self.assertEqual(reply["op"], 0)
        # Single use: the same ticket must not work twice.
        self.assertEqual(self.poll_v1({"ack": 0}, token=ticket)[0], 401)

    def test_v1_rejects_non_int_values_and_bad_auth(self):
        self.assertEqual(self.poll_v1({"ack": "0"})[0], 400)
        self.assertEqual(self.poll_v1({"ack": 0}, token="nope")[0], 401)

    def test_ticket_not_accepted_on_v2(self):
        _, created = self.admin_post("/admin/ticket", {})
        self.assertEqual(self.poll_v2(token=created["ticket"])[0], 401)


class TestParams(BridgeTestCase):
    def test_set_params_merges_and_is_delivered_on_poll(self):
        status, result = self.admin_post(
            "/admin/set_params", {"params": {"volume": 10, "label": "a"}})
        self.assertEqual(status, 200)
        self.assertEqual(result["paramsVersion"], 1)

        _, reply = self.poll_v2({"paramsVersion": 0})
        self.assertEqual(reply["params"], {"volume": 10, "label": "a"})
        self.assertEqual(reply["paramsVersion"], 1)

        # Merge: existing keys survive, null deletes, version increments.
        _, result = self.admin_post(
            "/admin/set_params", {"params": {"volume": 12, "label": None}})
        self.assertEqual(result["params"], {"volume": 12})
        self.assertEqual(result["paramsVersion"], 2)

        _, admin_status = self.admin_post("/admin/status")
        self.assertEqual(admin_status["params"], {"volume": 12})
        self.assertEqual(admin_status["paramsVersion"], 2)

    def test_reset_params(self):
        self.admin_post("/admin/set_params", {"params": {"x": 1}})
        _, result = self.admin_post("/admin/reset_params")
        self.assertEqual(result["params"], {})
        self.assertEqual(result["paramsVersion"], 2)
        _, reply = self.poll_v2()
        self.assertEqual(reply["params"], {})
        self.assertEqual(reply["paramsVersion"], 2)


class TestActionQueue(BridgeTestCase):
    def test_idempotent_until_ack_then_next(self):
        _, first = self.admin_post(
            "/admin/action", {"op": 5, "args": {"value": 1}})
        _, second = self.admin_post(
            "/admin/action", {"op": 6, "args": {"value": 2}})
        self.assertEqual((first["id"], second["id"]), (1, 2))

        # Same head command is re-sent until acked.
        for _ in range(3):
            _, reply = self.poll_v2({"ack": 0})
            self.assertEqual((reply["id"], reply["op"]), (1, 5))
            self.assertEqual(reply["args"], {"value": 1})

        _, reply = self.poll_v2({"ack": 1})
        self.assertEqual((reply["id"], reply["op"]), (2, 6))

        _, reply = self.poll_v2({"ack": 2})
        self.assertEqual((reply["id"], reply["op"]), (0, 0))  # heartbeat

    def test_v1_sees_int_args_and_ack(self):
        self.admin_post("/admin/action", {"op": 7, "args": {"value": 3,
                                                            "name": "x"}})
        _, reply = self.poll_v1({"ack": 0})
        self.assertEqual(reply["id"], 1)
        self.assertEqual(reply["op"], 7)
        self.assertEqual(reply["value"], 3)  # int args flattened for v1
        self.assertNotIn("name", reply)      # non-int args are v2-only
        _, reply = self.poll_v1({"ack": 1})
        self.assertEqual(reply["op"], 0)

    def test_action_validation(self):
        self.assertEqual(
            self.admin_post("/admin/action", {"op": 0, "args": {}})[0], 400)
        self.assertEqual(
            self.admin_post("/admin/action", {"args": {}})[0], 400)
        self.assertEqual(
            self.admin_post("/admin/action",
                            {"op": 1, "args": [1]})[0], 400)


class TestRouting(BridgeTestCase):
    def test_public_404_for_everything_else(self):
        for method, path in [
            ("GET", "/ls6/v2/poll"),
            ("GET", "/ls6/v1/poll"),
            ("POST", "/ls6/v3/poll"),
            ("POST", "/admin/status"),   # admin must not exist on public port
            ("GET", "/"),
            ("POST", "/ls6/v2/poll/extra"),
        ]:
            status, _ = self.request(self.public_port, method, path, {},
                                     token=TEST_PASSWORD)
            self.assertEqual(status, 404, f"{method} {path}")

    def test_admin_unknown_path_404(self):
        self.assertEqual(self.admin_post("/admin/nope")[0], 404)
        status, _ = self.request(self.admin_port, "GET", "/ls6/v2/poll")
        self.assertEqual(status, 404)

    def test_admin_refuses_non_loopback_bind(self):
        with self.assertRaises(ValueError):
            bridge.make_servers(self.state, ("127.0.0.1", 0), ("0.0.0.0", 0))


class TestPersistence(unittest.TestCase):
    def test_params_version_and_queue_survive_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "state.json")
            state = bridge.BridgeState(
                password_sha256=TEST_PASSWORD_SHA256, state_file=path)
            state.set_params({"volume": 10})
            state.enqueue_action(5, {"value": 1})
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)

            restarted = bridge.BridgeState(
                password_sha256=TEST_PASSWORD_SHA256, state_file=path)
            self.assertEqual(restarted.params, {"volume": 10})
            self.assertEqual(restarted.params_version, 1)
            self.assertEqual(restarted.next_id, 2)  # ids stay monotonic
            reply = restarted.poll_v2({"ack": 0})
            self.assertEqual((reply["id"], reply["op"]), (1, 5))

    def test_step_named_actions_and_step_state(self):
        state = bridge.BridgeState(password_sha256=TEST_PASSWORD_SHA256)
        for name, op in [("advance", 12), ("refresh", 13), ("retry", 14),
                         ("skip", 15), ("rescan", 16)]:
            self.assertEqual(state.enqueue_action(name, {})["op"], op)
        state.poll_v2({"ack": 0, "state": {"stepStage": 3},
                       "step": {"stageName": "wifi", "paused": True,
                                "nextAction": "advance_join_wifi"},
                       "stuck": {"stage": "wifi", "ageMs": 12000,
                                 "suggestion": "manual join"}})
        status = state.status()
        self.assertEqual(status["step"]["stageName"], "wifi")
        self.assertTrue(status["step"]["paused"])
        self.assertEqual(status["stuck"]["stage"], "wifi")
        self.assertEqual(status["stuck"]["ageMs"], 12000)


if __name__ == "__main__":
    unittest.main()

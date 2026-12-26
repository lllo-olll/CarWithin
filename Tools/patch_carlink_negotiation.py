"""LS6 V12: 认证后车机不回拨时的协商兜底。

实车日志 (2026-12-26 16:22) 事实: 完整认证通过、确认帧已发, 但 10 秒内
控制/证书/媒体/RTSP/触控五个监听端口零反向连接, projection_timeout。
平板 MiAuto 成功轮在认证后 42ms 内全部回拨, method24->25 随即完成。
所以卡点不是格式上报, 而是 LS6 (auth version 0x0001) 不回拨。

本补丁三件事, 均不触碰认证:
1. projection_timeout 10s -> 30s, 给慢车机和兜底拨号留时间。
2. 认证后 3 秒仍无控制通道反向连接时, 主动拨车机同名端口
   (control/cert/media/rtsp/uibc), 成功则按 Accepted 注入事件循环,
   后续 method24 等逻辑与回拨路径完全一致。拨号结果逐端口记诊断。
   这是实验性兜底: 若车机在这些端口上是服务端, 协商可继续;
   若车机只认回拨, 拨号会失败或被关, 日志能区分。
3. 等待期每 2 秒记一行 negotiation wait 状态 (各通道是否已连接、
   configured/certified), 超时时一眼看出死在哪。
另: 反向连接来源 IP 放宽到与车机同 /24 (原实现只认车机 IP 本身,
且静默丢弃, 无日志); 会话密钥加密与证书校验不变。
"""
from pathlib import Path
import sys


def replace_once(path, original, replacement):
    source = path.read_text(encoding="utf-8")
    if replacement in source:
        assert source.count(replacement) == 1, f"duplicated patch in {path.name}"
        return
    assert source.count(original) == 1, f"Unexpected upstream layout: {path.name}"
    path.write_text(source.replace(original, replacement), encoding="utf-8")


upstream = Path(sys.argv[1])
session = upstream / "rust/oxp-clink/src/session.rs"
transport = upstream / "rust/oxp-clink/src/transport.rs"

# --- transport: 主动拨号入口 + 同 /24 来源放宽 ---
replace_once(
    transport,
    """    fn authenticated(&self) -> Result<()>;
    /// Allow another reverse connection after an optional channel closes.
    fn release(&self, _: u16) {}
}""",
    """    fn authenticated(&self) -> Result<()>;
    /// Allow another reverse connection after an optional channel closes.
    fn release(&self, _: u16) {}
    /// LS6 V12: dial the head unit's same-named service port when it never
    /// dials back after authentication. Default: unsupported.
    fn dial(&self, _service: u16, _timeout: Duration) -> Result<Arc<dyn ClinkStream>> {
        Err("dial_unsupported".into())
    }
}""",
)
replace_once(
    transport,
    """    fn authenticated(&self) -> Result<()> {
        Ok(())
    }
    fn release(&self, service: u16) {""",
    """    fn authenticated(&self) -> Result<()> {
        Ok(())
    }
    fn dial(&self, service: u16, timeout: Duration) -> Result<Arc<dyn ClinkStream>> {
        let socket = self.sockets.connect(
            self.addresses.local_ipv4,
            self.addresses.head_unit_ipv4,
            service,
            timeout,
        )?;
        socket.set_nodelay(true)?;
        Ok(Arc::new(socket))
    }
    fn release(&self, service: u16) {""",
)
replace_once(
    transport,
    """                            if gate.load(Ordering::Acquire) || address.ip() != IpAddr::V4(peer) {
                                continue;
                            }""",
    """                            // LS6 V12: accept reverse connections from the head
                            // unit's /24, not only its exact address; some head
                            // units dial back from a second interface address.
                            let same_subnet = match address.ip() {
                                IpAddr::V4(ip) => ip.octets()[..3] == peer.octets()[..3],
                                _ => false,
                            };
                            if gate.load(Ordering::Acquire) || !same_subnet {
                                continue;
                            }""",
)

# --- session: 超时延长 ---
replace_once(
    session,
    "        let deadline = (self.options.clock)() + Duration::from_secs(10);",
    "        // LS6 V12/Remote: negotiation timeout from remote params env\n"
    "        // LS6_NEG_TIMEOUT_SECS (default 30, clamp 5..120).\n"
    "        let neg_secs = std::env::var(\"LS6_NEG_TIMEOUT_SECS\").ok()\n"
    "            .and_then(|v| v.parse::<u64>().ok()).unwrap_or(30).clamp(5, 120);\n"
    "        let deadline = (self.options.clock)() + Duration::from_secs(neg_secs);",
)

# --- session: 等待状态日志 + 主动拨号兜底 ---
replace_once(
    session,
    """        let neg_secs = std::env::var("LS6_NEG_TIMEOUT_SECS").ok()
            .and_then(|v| v.parse::<u64>().ok()).unwrap_or(30).clamp(5, 120);
        let deadline = (self.options.clock)() + Duration::from_secs(neg_secs);
        let mut started_playing = false;""",
    """        let neg_secs = std::env::var("LS6_NEG_TIMEOUT_SECS").ok()
            .and_then(|v| v.parse::<u64>().ok()).unwrap_or(30).clamp(5, 120);
        let deadline = (self.options.clock)() + Duration::from_secs(neg_secs);
        let negotiation_started = (self.options.clock)();
        let mut next_wait_log = negotiation_started;
        let mut fallback_dialed = false;
        let mut started_playing = false;""",
)
replace_once(
    session,
    """            owner.update_microphone()?;
            if self.is_playing() {
                started_playing = true;
            }""",
    """            // LS6 V12: while negotiating, log which channels have connected
            // so a timeout shows exactly where it died; if the head unit
            // never dials back, dial its same-named ports once as fallback.
            if !started_playing && !self.is_playing() {
                if now >= next_wait_log {
                    next_wait_log = now + Duration::from_secs(2);
                    self.listener.diagnostic(&format!(
                        "negotiation wait elapsed_ms={} control={} cert={} media={} rtsp={} uibc={} configured={} certified={} fallback_dialed={}",
                        now.duration_since(negotiation_started).as_millis(),
                        owner.sockets.contains_key(&ports.control),
                        owner.sockets.contains_key(&ports.cert),
                        owner.sockets.contains_key(&ports.media),
                        owner.sockets.contains_key(&ports.rtsp),
                        owner.sockets.contains_key(&ports.uibc),
                        owner.configured,
                        owner.certified,
                        fallback_dialed,
                    ));
                }
                let dial_enabled = std::env::var("LS6_DIAL_ENABLED")
                    .map(|v| v != "0").unwrap_or(true);
                let dial_delay = std::env::var("LS6_DIAL_DELAY_SECS").ok()
                    .and_then(|v| v.parse::<u64>().ok()).unwrap_or(3).min(30);
                if dial_enabled && !fallback_dialed
                    && now.duration_since(negotiation_started) >= Duration::from_secs(dial_delay)
                    && !owner.sockets.contains_key(&ports.control)
                {
                    fallback_dialed = true;
                    self.listener
                        .diagnostic("negotiation fallback_dial start reason=no_control_reverse_connection");
                    for service in [ports.control, ports.cert, ports.media, ports.rtsp, ports.uibc]
                    {
                        if owner.sockets.contains_key(&service) {
                            continue;
                        }
                        let transport = a.transport.clone();
                        let shared = self.shared.clone();
                        let tx = tx.clone();
                        let listener = self.listener.clone();
                        spawn(format!("clink-fallback-dial-{service}"), move || {
                            match transport.dial(service, Duration::from_secs(3)) {
                                Ok(socket) => {
                                    listener.diagnostic(&format!(
                                        "negotiation fallback_dial service={service} connected=true"
                                    ));
                                    shared.resources.lock().unwrap().push(socket.clone());
                                    enqueue(&shared, &tx, Event::Accepted(service, socket.clone()));
                                    let mut buffer = [0; 65536];
                                    let mut cause = None;
                                    while !stopped(&shared) {
                                        match socket.read(&mut buffer) {
                                            Ok(0) => break,
                                            Ok(n) => enqueue(
                                                &shared,
                                                &tx,
                                                Event::Bytes(service, buffer[..n].to_vec()),
                                            ),
                                            Err(e) => {
                                                cause = Some(e.to_string());
                                                break;
                                            }
                                        }
                                    }
                                    enqueue(&shared, &tx, Event::Closed(service, cause));
                                }
                                Err(e) => {
                                    listener.diagnostic(&format!(
                                        "negotiation fallback_dial service={service} connected=false error={}",
                                        error_class(e.as_ref())
                                    ));
                                }
                            }
                        });
                    }
                }
            }
            owner.update_microphone()?;
            if self.is_playing() {
                started_playing = true;
            }""",
)
# 兜底拨号的非控制通道被车机关闭时不杀会话 (车机可能只接受部分端口),
# 只记日志并移除 socket; 控制通道关闭仍按上游行为报错。
replace_once(
    session,
    """                Some(Event::Closed(service, cause)) => {
                    if service == ports.sensor {
                        owner.close_sensor(true);
                    } else if service != ports.cert || !owner.certified {""",
    """                Some(Event::Closed(service, cause)) => {
                    if service == ports.sensor {
                        owner.close_sensor(true);
                    } else if fallback_dialed && !started_playing && service != ports.control {
                        owner.sockets.remove(&service);
                        self.listener.diagnostic(&format!(
                            "negotiation fallback_channel_closed service={service} ignored=true"
                        ));
                    } else if service != ports.cert || !owner.certified {""",
)
print("patch_carlink_negotiation: ok")

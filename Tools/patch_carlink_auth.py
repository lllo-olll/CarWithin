"""LS6 V11: 快速认证被拒时自动降级完整认证。

智己 LS6 不认已有信任时回结果码 3 (InternalError) 而非 1 (PinRequired)，
上游对码 3 直接失败、无降级，发送端没机会改走连接码流程。
本补丁把"快速认证收到码 1 或码 3"统一降级：同 socket、序号 +2、
询问连接码、带字段 2/3 重发完整认证，只重试一次（retries 计数不变）。
完整认证仍回码 3 时保持上游报错行为。诊断只记布尔/枚举，不记连接码。
"""
from pathlib import Path
import sys

path = Path(sys.argv[1]) / "rust/oxp-clink/src/session.rs"
source = path.read_text(encoding="utf-8")

original = """                if result == Some(AuthResult::PinRequired) && !full {
                    let old = retries;
                    retries += 1;
                    if old == 0 {
                        full = true;"""
replacement = """                if matches!(
                    result,
                    Some(AuthResult::PinRequired) | Some(AuthResult::InternalError)
                ) && !full
                {
                    // LS6 V11: head units that reject a stored trust with
                    // InternalError (3) instead of PinRequired (1) still get
                    // one downgrade to full PIN authentication on this socket.
                    self.listener.diagnostic(&format!(
                        "auth downgrade quick=true result={:?} retry={}",
                        result.unwrap(),
                        retries
                    ));
                    let old = retries;
                    retries += 1;
                    if old == 0 {
                        full = true;"""
if replacement not in source:
    assert source.count(original) == 1, "Unexpected upstream auth downgrade layout"
    source = source.replace(original, replacement)
else:
    assert source.count(replacement) == 1

# 协商诊断：区分未收到配置确认 (method 25) 与证书通道未就绪；
# 格式上报本身可选，上游已用 1280x720 兜底推进，不在此等待。
original = """                    self.display = control::display(&body, &self.display)?;
                    self.configured = true;"""
replacement = """                    self.display = control::display(&body, &self.display)?;
                    self.configured = true;
                    self.session
                        .listener
                        .diagnostic("negotiation configured=true (method25 ack)");"""
if replacement not in source:
    assert source.count(original) == 1, "Unexpected upstream configured layout"
    source = source.replace(original, replacement)
else:
    assert source.count(replacement) == 1

original = """            self.certified = true;
        }"""
replacement = """            self.certified = true;
            self.session
                .listener
                .diagnostic("negotiation certified=true (certificate channel)");
        }"""
if replacement not in source:
    assert source.count(original) == 1, "Unexpected upstream certified layout"
    source = source.replace(original, replacement)
else:
    assert source.count(replacement) == 1

path.write_text(source, encoding="utf-8")

import UIKit
import Network

/// LS6 远程测试 Agent 通道（V13-Remote，独立分支 ls6-remote-agent）。
///
/// 用户在建链页粘贴一次临时配对码授权后，电脑端 Agent 经
/// `POST https://jingtao.duckdns.org/ls6/v1/poll`（Bearer 配对码）下发指令，
/// 本模块回传脱敏状态快照。协议与旧远程版（补丁仓库字符串注入版）兼容：
/// 请求体仍是 `[String: Int]`，旧字段 ack/state/kind/delay/elapsed/sent/write/
/// sub/subcode/first/size/bytes/count/error 保留，新字段 ble/devices/rssi/mode/
/// round/net/stage/diag 为附加整数，旧服务端忽略即可。
/// 回复仍是 `[String: Int]`：id/op/kind/delay 必备，pc/progress/total 可选；
/// 新增可选字段 mode（1...6）/index（候选序号），旧服务端不发时取默认值。
///
/// op 语义：0=心跳/仅回传状态，1=发起一轮 BLE 建链（kind=1001/1002，
/// delay=-1...5000，4999 表示先订阅兼容顺序），2=停止整个远程会话，
/// 3=开始/停止扫描（kind 0=停 1=开始），4=选择候选车机（index，缺省选信号最强），
/// 5=切换 BLE 模式（mode 1...6），6=立即回传诊断摘要，7=停止当前轮次但保留会话。
/// 12=步进推进，13=刷新状态，14=重试当前阶段，15=跳过当前阶段，16=重新扫描。
/// 未知 op 只确认不执行。
///
/// 安全边界：只回传阶段、计数、耗时与错误码等元数据；绝不回传连接码、
/// SSID、Wi-Fi 口令、密钥或身份文件。配对码只存内存，不落盘、不进日志。
/// 本地一键停止（点横幅或建链页远程行）与切后台自动停止（未取得网络参数时）
/// 始终有效；会话上限 20 分钟、建链轮次上限由建链页控制（6 轮）。
struct LS6RemoteCommand {
    let id: Int
    let op: Int
    let kind: Int
    let delay: Int
    let mode: Int
    let index: Int
    /// v2 附加参数（op=8 应用参数时为参数字典；其余 op 的 args 原样透传）。
    var args: [String: Any] = [:]
}

private final class LS6RemoteNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 车机热点无外网时改走蜂窝的兜底通道：手写 HTTP/1.0 over TLS，
/// 只连固定主机与路径，响应体上限 1 KB。
@MainActor private final class LS6RemoteCellular {
    private var conn: NWConnection?
    private var buffer = Data()
    private var completion: ((Int, Data) -> Void)?

    func cancel() {
        completion = nil
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        conn = nil
    }

    private func finish(_ code: Int = 0, _ data: Data = Data()) {
        let done = completion
        cancel()
        done?(code, data)
    }

    func start(key: String, body: Data, done: @escaping (Int, Data) -> Void) {
        cancel()
        buffer.removeAll()
        completion = done
        let host = "jingtao.duckdns.org"
        let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        params.requiredInterfaceType = .cellular
        let c = NWConnection(host: NWEndpoint.Host(host), port: 443, using: params)
        conn = c
        let head = "POST /ls6/v2/poll HTTP/1.0\r\nHost: " + host
            + "\r\nAuthorization: Bearer " + key
            + "\r\nContent-Type: application/json\r\nContent-Length: " + String(body.count)
            + "\r\nConnection: close\r\n\r\n"
        let payload = Data(head.utf8) + body
        c.stateUpdateHandler = { [weak self, weak c] state in
            DispatchQueue.main.async {
                guard let self, let c, self.conn === c else { return }
                switch state {
                case .ready:
                    c.send(content: payload, completion: .contentProcessed { [weak self, weak c] error in
                        DispatchQueue.main.async {
                            guard let self, let c, self.conn === c else { return }
                            if error != nil { self.finish() } else { self.read(c) }
                        }
                    })
                case .failed, .cancelled:
                    self.finish()
                default:
                    break
                }
            }
        }
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak c] in
            guard let self, let c, self.conn === c else { return }
            self.finish()
        }
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak c] bytes, _, eof, error in
            DispatchQueue.main.async {
                guard let self, let c, self.conn === c else { return }
                if let bytes { self.buffer.append(bytes) }
                guard self.buffer.count <= 65536 else { self.finish(); return }
                if let split = self.buffer.range(of: Data("\r\n\r\n".utf8)),
                   let header = String(data: self.buffer[..<split.lowerBound], encoding: .utf8) {
                    let body = Data(self.buffer[split.upperBound...])
                    let words = header.split(separator: " ")
                    let length = header.lowercased().components(separatedBy: "\r\n")
                        .first(where: { $0.hasPrefix("content-length:") })
                        .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
                    if eof || length == body.count {
                        guard words.count > 1, let code = Int(words[1]), body.count <= 32768 else {
                            self.finish(); return
                        }
                        self.finish(code, body)
                        return
                    }
                }
                if eof || error != nil { self.finish() } else { self.read(c) }
            }
        }
    }
}

@MainActor final class LS6RemoteAgent {
    /// 建链页提供当前脱敏快照（不含 ack/stage，由本模块填充）。
    var snapshotProvider: (() -> [String: Int])?
    /// v2：最近事件摘要与日志尾部（调用方脱敏后提供）。
    var eventsProvider: (() -> [String])?
    var logTailProvider: (() -> [String])?
    /// 步进模式状态（stageName/paused/nextAction 等字符串字段）。
    var stepInfoProvider: (() -> [String: Any])?
    /// 卡顿信息（stage/ageMs/suggestion），无卡顿返回空字典。
    var stuckInfoProvider: (() -> [String: Any])?
    /// v2 参数已应用回调（新版本号），建链页据此同步模式等 UI 状态。
    var onParamsApplied: ((Int) -> Void)?
    /// 收到新指令时回调；重复 id 不会再次回调（幂等）。
    var onCommand: ((LS6RemoteCommand) -> Void)?
    /// 会话被服务端/超时终止时回调，参数为横幅文案。
    var onTerminated: ((String) -> Void)?
    /// 用户点横幅本地停止。
    var onLocalStop: (() -> Void)?
    /// 链路状态文案变化（在线/重连/电脑心跳）。
    var onLinkText: ((String) -> Void)?

    /// 取得网络参数后交接给主界面继续回传协商/Playing 阶段。
    static var handoff: LS6RemoteAgent?

    private let key: String
    private let session: URLSession
    private let cellular = LS6RemoteCellular()
    private let banner = UIButton(type: .system)
    private let started = ProcessInfo.processInfo.systemUptime
    private var lastOK = ProcessInfo.processInfo.systemUptime
    private var nextSendAt: TimeInterval = 0
    private var live = true
    private var waiting = false
    private var useCellular = false
    private var failures = 0
    private var generation = 0
    private var task: URLSessionDataTask?
    private var queue: [[String: Int]] = []
    private var lastSample: [String: Int]?
    private var frozen: [String: Int]?
    private var ack = 0
    private var stage = 0
    private var terminating = false
    private var terminalText = "远程测试已停止"
    private var hostAge = -1
    private var progress = 0
    private var totalSteps = 0
    private var pathName = ""
    private var computerSeen = false
    private var notifiedDone = false

    /// 会话上限可远程配置，硬上限 3600 秒。
    static var sessionLimit: TimeInterval {
        TimeInterval(min(3600, max(60, LS6RemoteParams.int("sessionLimitSec"))))
    }
    static let silenceLimit: TimeInterval = 150

    init(key: String) {
        self.key = key
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        cfg.allowsCellularAccess = true
        cfg.waitsForConnectivity = false
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        session = URLSession(configuration: cfg, delegate: LS6RemoteNoRedirect(), delegateQueue: nil)
    }

    static func idleSnapshot() -> [String: Int] {
        ["state": 0, "kind": 0, "delay": 0, "elapsed": 0, "sent": -1, "write": -1,
         "sub": -1, "subcode": -1, "first": -1, "size": 0, "bytes": 0, "count": 0,
         "error": -1, "ble": 0, "devices": 0, "rssi": 0, "mode": 0, "round": 0,
         "net": 0, "stage": 0, "diag": 0, "candidateAgeMs": -1]
    }

    // MARK: - 生命周期

    func start(in window: UIWindow?) {
        showBanner(window)
        tick()
    }

    /// 本地停止：通知服务端 state=9 后关闭。complete=true 表示正常完成。
    func stop(reason: String, complete: Bool = false) {
        guard live else { return }
        terminalText = reason
        terminating = complete
        close(notifyServer: true)
    }

    /// 取得网络参数后调用：切蜂窝回传，建链页回调解除，横幅保留。
    func transferToHandoff() {
        Self.handoff?.close(notifyServer: false)
        Self.handoff = self
        transition(8)
        snapshotProvider = nil
        onCommand = nil
        onTerminated = nil
        onLinkText = nil
        onLocalStop = nil
        stuckInfoProvider = nil
    }

    /// 阶段推进：8=已取网络参数，4=协商中，6=Playing，9=流程结束。
    func transition(_ next: Int) {
        guard live, !terminating else { return }
        if frozen == nil { frozen = snapshotProvider?() }
        if next == 8 { useCellular = true }
        stage = next
        if next == 6 || next == 9 { terminating = true }
        capture()
        sendIfDue(force: true)
    }

    private func close(notifyServer: Bool) {
        guard live else { return }
        live = false
        finalBanner()
        cellular.cancel()
        task?.cancel()
        if notifyServer && !terminating {
            var status = lastSample ?? Self.idleSnapshot()
            status["ack"] = ack
            status["state"] = 9
            status["stage"] = stage
            session.dataTask(with: request(status)) { _, _, _ in }.resume()
        }
        session.finishTasksAndInvalidate()
        if Self.handoff === self { Self.handoff = nil }
        snapshotProvider = nil
        onCommand = nil
        onTerminated = nil
        onLinkText = nil
        onLocalStop = nil
        stuckInfoProvider = nil
    }

    private func terminate(reason: String) {
        guard live else { return }
        terminalText = reason
        let notify = onTerminated
        close(notifyServer: false)
        notify?(reason)
    }

    /// op13 刷新状态：立即捕获并强制回传完整状态（含日志尾部）。
    func refreshNow() {
        capture()
        sendIfDue(force: true)
    }

    // MARK: - 轮询

    private func tick() {
        guard live else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - started < Self.sessionLimit, now - lastOK < Self.silenceLimit else {
            terminate(reason: now - started >= Self.sessionLimit
                      ? "会话已到期（20 分钟）" : "网络超时，未回传记录请在手机查看")
            return
        }
        updateBanner()
        if UIApplication.shared.applicationState == .active {
            capture()
            sendIfDue()
        }
        let interval = Double(min(5000, max(500, LS6RemoteParams.int("pollIntervalMs")))) / 1000
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in self?.tick() }
    }

    private func capture() {
        var state = frozen ?? snapshotProvider?() ?? Self.idleSnapshot()
        state["ack"] = ack
        state["stage"] = stage
        if stage > 0 { state["state"] = stage }
        if lastSample != state {
            lastSample = state
            if queue.count >= 40 { queue.removeFirst() }
            queue.append(state)
        }
    }

    /// 指数退避：连续失败间隔 1/2/4/8/16 秒封顶 30 秒；失败两次后切蜂窝通道，
    /// 成功后恢复 1 秒节奏。force 用于阶段跃迁立即回传。
    private func sendIfDue(force: Bool = false) {
        guard live, !waiting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextSendAt else { return }
        guard let status = queue.first ?? lastSample else { return }
        waiting = true
        generation += 1
        let round = generation
        if useCellular {
            cellular.start(key: key, body: request(status).httpBody ?? Data()) { [weak self] code, data in
                self?.received(round: round, status: status, code: code, data: data)
            }
        } else {
            task = session.dataTask(with: request(status)) { [weak self] data, response, _ in
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async { [weak self] in
                    self?.received(round: round, status: status, code: code, data: data ?? Data())
                }
            }
            task?.resume()
        }
    }

    private func request(_ state: [String: Int]) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://jingtao.duckdns.org/ls6/v2/poll")!)
        r.httpMethod = "POST"
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // v2 信封：state 保留旧快照字段，params 回传已应用参数与版本，
        // events/logTail 为脱敏摘要。服务端兼容 v1 时忽略附加字段。
        var envelope: [String: Any] = [
            "ack": state["ack"] ?? ack,
            "state": state,
            "paramsVersion": LS6RemoteParams.version,
            "params": LS6RemoteParams.all,
            "events": eventsProvider?() ?? [],
            "logTail": logTailProvider?() ?? [],
        ]
        if let step = stepInfoProvider?() { envelope["step"] = step }
        if let stuck = stuckInfoProvider?(), !stuck.isEmpty { envelope["stuck"] = stuck }
        r.httpBody = try? JSONSerialization.data(withJSONObject: envelope)
        return r
    }

    private func received(round: Int, status: [String: Int], code: Int, data: Data) {
        guard live, generation == round else { return }
        waiting = false
        if code == 403 || code == 400 {
            terminate(reason: "会话已关闭或配对码无效")
            return
        }
        // v2 回复为对象 {id,op,args,params,paramsVersion,pc,progress,total}；
        // v1 回复为纯 [String:Int]。统一归一化为 reply 整数表 + args/params。
        var reply: [String: Int] = [:]
        var args: [String: Any] = [:]
        var incomingParams: [String: Any]?
        var serverParamsVersion: Int?
        if code == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (k, v) in obj { if let n = v as? NSNumber { reply[k] = n.intValue } }
            args = obj["args"] as? [String: Any] ?? [:]
            incomingParams = obj["params"] as? [String: Any]
                ?? args["params"] as? [String: Any]
            serverParamsVersion = (obj["paramsVersion"] as? NSNumber)?.intValue
        }
        guard code == 200, let id = reply["id"], let op = reply["op"] else {
            failures += 1
            if failures >= 2 { useCellular.toggle() }
            let backoff = min(30.0, pow(2.0, Double(min(failures - 1, 5))))
            nextSendAt = ProcessInfo.processInfo.systemUptime + backoff
            onLinkText?("切网重连中 · 已缓存 \(queue.count) 条")
            updateBanner()
            return
        }
        lastOK = ProcessInfo.processInfo.systemUptime
        failures = 0
        nextSendAt = 0
        if queue.first == status { queue.removeFirst() }
        if status["state"] == 6 || status["state"] == 9 {
            close(notifyServer: false)
            return
        }
        pathName = useCellular ? "蜂窝网络" : "系统网络"
        hostAge = reply["pc"] ?? (op == 1 ? 0 : -1)
        progress = reply["progress"] ?? 0
        totalSteps = reply["total"] ?? 0
        updateBanner()
        onLinkText?(hostAge >= 0 && hostAge < 6 ? "电脑已连接" : "VPS 在线")

        // 参数下发独立于指令幂等：版本更新即应用并回传新版本。
        if let incomingParams, !incomingParams.isEmpty,
           (serverParamsVersion ?? Int.max) > LS6RemoteParams.version {
            let applied = LS6RemoteParams.apply(incomingParams, serverVersion: serverParamsVersion)
            onParamsApplied?(applied)
            capture()
        }
        // 幂等：id 不大于已确认序号的指令不重复执行，只回传状态。
        if id > ack {
            if op == 2 {
                ack = id
                terminate(reason: "电脑已停止测试")
                return
            }
            if UIApplication.shared.applicationState == .active {
                ack = id
                onCommand?(LS6RemoteCommand(
                    id: id, op: op,
                    kind: (args["kind"] as? NSNumber)?.intValue ?? reply["kind"] ?? 0,
                    delay: (args["delay"] as? NSNumber)?.intValue ?? reply["delay"] ?? -1,
                    mode: (args["mode"] as? NSNumber)?.intValue ?? reply["mode"] ?? 0,
                    index: (args["index"] as? NSNumber)?.intValue ?? reply["index"] ?? -1,
                    args: args))
                capture()
            }
        }
        if !queue.isEmpty && UIApplication.shared.applicationState == .active {
            sendIfDue(force: true)
        }
    }

    // MARK: - 横幅

    private func showBanner(_ host: UIWindow?) {
        guard let host else { return }
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.titleLabel?.numberOfLines = 3
        banner.titleLabel?.textAlignment = .center
        banner.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        banner.titleLabel?.adjustsFontSizeToFitWidth = true
        banner.titleLabel?.minimumScaleFactor = 0.75
        banner.setTitleColor(.white, for: .normal)
        banner.layer.cornerRadius = 12
        banner.clipsToBounds = true
        banner.accessibilityIdentifier = "LS6.LiveStatus"
        banner.addTarget(self, action: #selector(bannerTapped), for: .touchUpInside)
        host.addSubview(banner)
        let safe = host.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            banner.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            banner.topAnchor.constraint(equalTo: safe.topAnchor, constant: 50),
            banner.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -24),
            banner.heightAnchor.constraint(equalToConstant: 66)
        ])
        display("开始", "远程已连接", "点横幅停止", .systemIndigo)
    }

    @objc private func bannerTapped() {
        if let onLocalStop {
            onLocalStop()
        } else {
            stop(reason: "已本地停止远程测试")
        }
    }

    private var lastBannerText = ""
    /// 横幅文案稳定：相同文案不重设，避免每秒轮询刷新闪烁；
    /// 只在阶段/链路类别/卡顿状态变化时更新，不显示秒数计数。
    private func display(_ a: String, _ b: String, _ c: String, _ color: UIColor) {
        let text = a + "\n" + b + "\n" + c
        guard text != lastBannerText else { return }
        lastBannerText = text
        banner.setTitle(text, for: .normal)
        banner.backgroundColor = color.withAlphaComponent(0.97)
    }

    private func updateBanner() {
        let now = ProcessInfo.processInfo.systemUptime
        let silence = max(0, Int(now - lastOK))
        let wait = hostAge < 0 ? -1 : hostAge + silence
        let state = lastSample?["state"] ?? 0
        var phase = "等待开始"
        if stage == 8 { phase = "已收到网络参数 · 等待网络交接" }
        else if stage == 4 { phase = "正在协商投屏" }
        else if stage == 6 { phase = "Playing · 投屏会话已建立" }
        else if stage == 9 { phase = "投屏流程已结束" }
        else if ack > 0 {
            switch state {
            case 1: phase = "连接车机蓝牙"
            case 2: phase = "已写入 · 等待确认"
            case 3: phase = "写入已确认 · 等待回复"
            case 4: phase = "已收到数据 · 检查参数"
            case 5, 7:
                phase = progress == 3 ? "测试结束" : "本轮结束 · 准备下一轮"
            default: phase = "准备测试"
            }
        }
        // 卡顿提醒优先显示（稳定文案，说明卡在哪、可能需要手动操作什么）。
        if let stuck = stuckInfoProvider?(), let suggestion = stuck["suggestion"] as? String,
           !suggestion.isEmpty {
            display("开始", suggestion, "点横幅停止", .systemOrange)
            return
        }
        if failures > 0 || silence >= 5 {
            display("开始", "网络中断 · 自动重连中", "点横幅停止", .systemOrange)
        } else if !pathName.isEmpty {
            let ok = wait >= 0 && wait < 6
            let line = ok ? "远程在线"
                : (computerSeen ? "电脑心跳中断" : "等待电脑确认")
            display("开始", phase + " · " + line, "点横幅停止",
                    ok ? .systemTeal : .systemIndigo)
            if ok && !computerSeen {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            computerSeen = ok || computerSeen
            if (progress == 3) && (state == 5 || state == 7) && !notifiedDone {
                notifiedDone = true
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    private func finalBanner() {
        let wasPlaying = stage == 6 && terminating
        display("调试已结束",
                wasPlaying ? "Playing · 请确认实际画面" : terminalText,
                "可回电脑查看已回传记录",
                wasPlaying ? .systemTeal : .systemIndigo)
        if banner.superview != nil {
            UINotificationFeedbackGenerator().notificationOccurred(wasPlaying ? .success : .warning)
        }
        let label = banner
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { label.removeFromSuperview() }
    }
}

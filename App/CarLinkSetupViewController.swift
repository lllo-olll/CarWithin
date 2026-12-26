import UIKit
import Combine
import Network
import NetworkExtension
import AVFAudio

/// 本次已完成的网络准备结果；由调用页面接管，再用于现有 CarPlay/CarLink 会话。
/// 成功仅指 Wi-Fi 地址已取得，不等于连接码验证、车机出画或触控已通过。
struct CarLinkPreparedNetwork {
    let bootstrap: CarLinkNetworkBootstrap  // 当前车机返回的网络参数，包含口令，不可写入日志。
    let localAddress: String               // 当前 iPhone Wi-Fi 接口的 IPv4 地址。
    let headUnitAddress: String            // 新网络的 IPv4 网关；仍需由 CarLink 配对验证。
    let port: UInt16                       // BLE 返回的配对端口；返回 0 时使用协议默认端口。
    let bootstrapConnection: CarLinkDiscovery // 主队列交接 BLE 所有权；上层在配对完成、新建链或保留期届满时释放。
    let pendingPIN: CarLinkPendingPIN?       // 仅交给同一轮配对；不进入连接信息、设置或诊断报告。
}

/// 在同一个 iPhone App 内完成车机发现与网络引导，不依赖 MFi 身份即可打开。
/// 所有 UI、BLE 观察和会话状态都在主队列；只连接用户点击的候选车机。
final class CarLinkSetupViewController: UITableViewController {
    /// 准备结果只回调一次；调用方负责接入已有 CarLink 会话，不在此页面启动另一套媒体栈。
    var onPrepared: ((CarLinkPreparedNetwork) -> Void)?
    var onNetworkReceived: ((CarLinkNetworkBootstrap) -> Void)?
    var onCancelled: (() -> Void)? // 用户取消后通知上层抑制自动重开页面，不改变配对记录。
    private let discovery: CarLinkDiscovery
    private var observations = Set<AnyCancellable>()  // 页面持有订阅，销毁时取消，不跨页面回调。
    /// 表格当前显示的候选快照；行数、内容与点击均使用它，避免广播更新改变正在点击的行。
    private var displayedDevices: [CarLinkCandidate] = []
    /// 主队列合并刷新任务；触摸或滚动期间延后，关闭页面时取消，不用广播频率驱动整表重载。
    private var refreshTask: DispatchWorkItem?
    private var network: CarLinkNetworkBootstrap?     // 本轮 BLE 参数；取消／过期时清除。
    private var credentialDeadline: TimeInterval = 0 // 单调时钟截止时刻，不代表车机承诺的口令有效期。
    private var message = "打开车机 ICCOA CarLink 配对页，再扫描并选择你的车机。"
    private var pathMonitor: NWPathMonitor?
    private var handoffMonitor: NWPathMonitor?
    private var handoffGeneration = UUID()
    private var handoffSnapshot = ""
    private var lastPathSummary: String?              // 本轮取址已记录的路由摘要，只在摘要改变时追加，开始新取址时清空。
    private var networkTimeout: DispatchWorkItem?
    private var attempt = UUID()                     // 隔离上次加入网络的迟到系统回调。
    private var joining = false                      // 从申请加入到取址完成期间禁止重复发起。
    private var autoJoinAttempted = false              // 每组已交付参数仅自动申请一次，系统失败后允许手动重试。
    /// 本机描述文件是否允许自动入网；nil 表示未知，false 时不调用必然缺少授权的系统配置接口。
    private var provisioningAllowsAutoJoin: Bool?
    private var finished = false                     // 网络结果最多交付一次，返回上层后停止所有监听。
    private var exporting = false                    // 从请求导出到收到文件回调期间为 true，防止重复生成分享界面。
    private var autoScanStarted = false              // 每次用户打开此页只自动扫描一次。
    private var autoConnectAttempted = false         // 只自动选择上次选过的同一 BLE 标识，不重试其他设备。
    private var expiryTimer: Timer?
    private var pendingPIN: CarLinkPendingPIN? // 开始 BLE 前取得；取消／换设备清除，成功取址后转交主界面。
    // LS6 V13-Remote：远程 Agent 通道。授权一次后 Agent 可远程扫描/选车/建链/
    // 切模式/停止/拉诊断；本地点远程行或横幅、切后台（未取参数时）立即停止。
    private var remoteAgent: LS6RemoteAgent?
    private var remoteLabel = "开始"
    private var remoteVehicle: CarLinkCandidate?
    private var remoteRound = false
    private var remoteCount = 0
    private var remoteRoundStarted: TimeInterval = 0
    private var remoteLastState = 0
    /// op1 无候选时挂起的自动连接指令：自动扫描、发现即连，超时放弃。
    private var pendingRemoteAutoConnect: LS6RemoteCommand?
    /// 最近一轮远程建链指令（失败自动快速重试复用）；op7/停止时清除抑制重试。
    private var lastRemoteCommand: LS6RemoteCommand?
    private var lastStuckKey = ""
    private var lastTableReload: TimeInterval = 0
    private var joiningSince: TimeInterval = 0
    private var pendingRemoteAutoDeadline: TimeInterval = 0
    // 步进模式（stepMode 远程开关，默认关）：阶段边界暂停等 Agent 指令。
    // stage: 0空闲 1扫描 2 BLE建链(连接/写/订阅/等回复) 3加Wi-Fi 4配对认证 5协商 6播放 7结束/失败
    private var stepStage = 0
    private var stepPaused = false
    private var stepStageSince: TimeInterval = 0
    private var stepPendingRound: LS6RemoteCommand?
    private var stepPendingNetwork: CarLinkNetworkBootstrap?
    private var stepMode: Bool { LS6RemoteParams.bool("stepMode") }
    private let requestControl = UISegmentedControl(items: ["1", "2", "3", "4", "5", "6"])
    private let modeLabels = ["先订阅 · 热点", "先订阅 · 直连", "先请求 · 热点（原版）", "先请求 · 直连", "配置实验 · 热点", "配置实验 · 直连"]
    private func applyLS6Mode() {
        let index = max(0, min(5, requestControl.selectedSegmentIndex))
        LS6RemoteParams.syncMode(index + 1)
        let spec = LS6RemoteParams.modeSpec(index + 1)
        // 整套同步：请求类型、GATT 顺序、配置等待、LS6.json 有效参数。
        discovery.requestKind = LS6RemoteParams.isExplicit("requestKind")
            ? LS6RemoteParams.int("requestKind") : spec.requestKind
        discovery.requestBeforeSubscription = spec.requestBeforeSubscription
        discovery.ls6Wait = spec.configWait
        UserDefaults.standard.set(index, forKey: "ls6ModeIndex")
        LS6RemoteParams.sideEffects() // LS6.json 写有效 subscribeMs/keepWaiting
        discovery.recordNetworkStep("[LS6 V13] 模式" + String(index + 1) + " · " + modeLabels[index]
            + "，subscribeMs=" + String(LS6RemoteParams.effectiveSubscribeMs)
            + (LS6RemoteParams.isExplicit("subscribeMs") ? "（Agent显式）" : "（模式默认）")
            + "，keepWaitingOnError10=" + String(LS6RemoteParams.effectiveKeepWaitingOnError10)
            + "，requestKind=" + String(discovery.requestKind))
    }
     // 仅改变下一轮 BLE 请求，不重发当前请求。

    /// 日志沿用主界面的设置与文件导出入口；从管理器创建起就记录，避免遗漏首个蓝牙回调。
    init(onLog: @escaping (String) -> Void) {
        discovery = CarLinkDiscovery(onLog: onLog)
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("请使用 init(onLog:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "发现并连接车机"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "导出日志", style: .plain, target: self, action: #selector(exportLog))
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let profile = try? Data(contentsOf: url) {
            provisioningAllowsAutoJoin = CarLinkWiFiProvisioning.allowsHotspotConfiguration(profile: profile)
        }
        let capability = provisioningAllowsAutoJoin.map { $0 ? "描述文件允许" : "描述文件未授予，使用手动入网" } ?? "未能确定，由系统 API 返回结果判断"
        discovery.recordNetworkStep("自动 Wi-Fi 配置权限：\(capability)；不记录描述文件其他内容")
        // LS6 V10：未选过时默认模式 3（先请求·热点），V9 实车唯一过 BLE 门的模式
        requestControl.selectedSegmentIndex = UserDefaults.standard.object(forKey: "ls6ModeIndex") == nil
            ? 2 : min(5, max(0, UserDefaults.standard.integer(forKey: "ls6ModeIndex")))
        requestControl.addTarget(self, action: #selector(requestChanged), for: .valueChanged)
        LS6RemoteParams.sideEffects()
        requestControl.selectedSegmentIndex = LS6RemoteParams.int("mode") - 1
        applyLS6Mode()
        discovery.recordNetworkStep("LS6 V13，实际蓝牙顺序见本轮 GATT 日志")
        // @Published 在赋值前通知；下一轮主队列读取，避免表格显示旧状态。
        discovery.$status.sink { [weak self] _ in self?.refreshSoon() }.store(in: &observations)
        // RSSI 重复广播不改变可选设备，避免 reloadData 取消正在进行的行点击。
        discovery.$devices.removeDuplicates(by: { previous, current in
            previous.map(\.id) == current.map(\.id) && previous.map(\.name) == current.map(\.name)
        }).sink { [weak self] _ in
            self?.refreshSoon()
            DispatchQueue.main.async { self?.connectRememberedVehicle() }
        }.store(in: &observations)
        discovery.$bluetoothReady.sink { [weak self] ready in
            guard ready else { return }
            DispatchQueue.main.async {
                guard let self, !self.finished, !self.autoScanStarted, !self.discovery.busy else { return }
                self.autoScanStarted = true
                self.discovery.recordNetworkStep("用户打开建链页，自动开始一次扫描；仅尝试上次选中的车机")
                self.discovery.startScan()
            }
        }.store(in: &observations)
        discovery.$busy.sink { [weak self] _ in self?.refreshSoon() }.store(in: &observations)
        discovery.$networkBootstrap.sink { [weak self] parameters in
            guard let self, !self.finished, let parameters else { return }
            if self.remoteAgent != nil {
                self.remoteLabel = "蓝牙取址成功 · 切网监测中"
                self.remoteRound = false
                self.remoteLastState = 6
                self.remoteAgent?.transition(8)
            }
            self.network = parameters
            self.onNetworkReceived?(parameters)
            self.credentialDeadline = ProcessInfo.processInfo.systemUptime + 90
            self.message = "已收到网络参数，正在准备加入车机网络；系统无法自动加入时可手动连接。"
            self.startHandoffObservation(replyKind: parameters.kind)
            // 下一轮主队列再申请加入，等待 @Published 赋值及 BLE 门控交付收尾；不在发布回调中重入管理器。
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished, !self.joining, !self.autoJoinAttempted,
                      UIApplication.shared.applicationState == .active, self.network != nil else { return }
                if self.stepMode && self.remoteAgent != nil {
                    // 真暂停边界：已取得网络参数，加入 Wi-Fi 前等 Agent 推进(op12)。
                    self.stepPendingNetwork = parameters
                    self.setStepStage(3, paused: true)
                    self.discovery.recordNetworkStep("[LS6-Remote 步进] 已取得网络参数，暂停等待推进加入 Wi-Fi")
                    self.remoteAgent?.refreshNow()
                    return
                }
                self.autoJoinAttempted = true
                self.discovery.recordNetworkStep("有效参数已交付，准备按签名权限加入协商网络；BLE 保持中=\(self.discovery.isHoldingNetworkConnection)")
                self.join(parameters)
            }
            self.refreshSoon()
        }.store(in: &observations)
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.expireCredentials() }
        NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(returnedToForeground), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameInactive), name: UIApplication.willResignActiveNotification, object: nil)
    }

    deinit {
        pendingPIN?.clear()
        expiryTimer?.invalidate()
        refreshTask?.cancel()
        pathMonitor?.cancel()
        handoffMonitor?.cancel()
        networkTimeout?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// 关闭页面只取消本次 BLE 与取址操作，不移除用户的系统 Wi-Fi 或车机配对记录。
    @objc private func close() {
        stopRemote()
        onCancelled?()
        discovery.recordNetworkStep("用户关闭建链页；已保存的诊断记录不清空")
        finished = true
        stopHandoffObservation()
        refreshTask?.cancel()
        attempt = UUID()
        discovery.stop()
        discovery.clearNetworkInformation()
        network = nil
        pendingPIN?.clear()
        pendingPIN = nil
        pathMonitor?.cancel()
        networkTimeout?.cancel()
        expiryTimer?.invalidate()
        dismiss(animated: true)
    }

    /// 不申请后台蓝牙扫描；去系统设置手动联网时，保留未过期的参数供返回后确认。
    @objc private func enteredBackground() {
        if network == nil { stopRemote("切后台已停止远程测试") }
        discovery.recordNetworkStep("应用进入后台，暂停当前建链操作")
        if handoffMonitor != nil {
            discovery.recordNetworkStep("保留网络交接观察；iOS 可能挂起后台 App，回调时间不等同于车机实际关闭热点时间")
        }
        discovery.pauseForBackground()
        attempt = UUID()
        joining = false
        pathMonitor?.cancel()
        networkTimeout?.cancel()
        message = network == nil ? "扫描或连接已暂停，请返回后重新扫描。" : "手动加入协商出的网络后，请返回确认。"
        refreshSoon()
    }

    /// 返回前台只更新提示，不在用户未点击时自动重发车机请求。
    @objc private func returnedToForeground() {
        discovery.recordNetworkStep("应用回到前台；未自动重发连接请求")
        discovery.checkTimeouts()
        if let monitor = handoffMonitor { recordHandoff(monitor.currentPath, context: "回到前台采样", force: true) }
        refreshSoon()
    }

    /// 用户打开此页才允许自动重连；只使用此前主动选择的标识，实际身份仍需 CarLink 公钥校验。
    private func connectRememberedVehicle() {
        guard !finished, !autoConnectAttempted, !discovery.busy, network == nil,
              presentedViewController == nil, UIApplication.shared.applicationState == .active,
              let saved = UserDefaults.standard.string(forKey: "cwVehicleLinkVehicleID"),
              let id = UUID(uuidString: saved), let device = discovery.devices.first(where: { $0.id == id }) else { return }
        autoConnectAttempted = true
        discovery.recordNetworkStep("扫描到上次选中的车机，先准备本轮配对输入；未跳过配对验证")
        prepareConnection(device)
    }

    /// 车机进入 CarLink 页即显示连接码；先取得输入，再消耗 BLE／热点的建链等待时间。
    private func prepareConnection(_ device: CarLinkCandidate) {
        guard !finished, !discovery.busy, presentedViewController == nil else { return }
        pendingPIN?.clear()
        pendingPIN = nil
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CarLinkDirect", isDirectory: true)
        // LS6 V13：恢复 V9 默认（强制询问连接码默认关）；连接码不在 BLE 前预问，
        // 改为协议库认证需要时按需弹窗（ReceiverViewController.presentCarLinkPairing），
        // 避免 MiAuto 30 秒刷新使预问的码在认证前过期。快速认证被拒时协议库
        // 自动降级完整认证并请求连接码（V11 补丁）。
        let ls6AskPin = UserDefaults.standard.bool(forKey: "ls6AskPin")
        var ls6Migrated = false
        if let root {
            ls6Migrated = (try? CarLinkPairingStore.prepareDirectory(
                root: root, vehicleID: device.id))?.migratedLegacyPeer ?? false
        }
        let ls6HasTrust = root.map { CarLinkPairingStore.hasStoredPeer(root: $0, vehicleID: device.id) } ?? false
        discovery.recordNetworkStep("[LS6 V13 认证诊断] 本地信任记录存在=\(ls6HasTrust)，强制询问连接码=\(ls6AskPin)，已迁移历史全局信任=\(ls6Migrated)，广播身份可解析=\(device.identity != nil)")
        if ls6HasTrust {
            discovery.recordNetworkStep("已有本地车机信任候选，先尝试协议快速认证；若对端要求连接码仍弹窗输入")
        } else {
            discovery.recordNetworkStep("无本地信任，连接码将在认证需要时弹窗输入，不提前预问")
        }
        discovery.requestNetwork(device)
    }

    // MARK: - LS6 V13-Remote 远程 Agent

    private func stopRemote(_ info: String = "远程测试已关闭") {
        guard let agent = remoteAgent else { return }
        remoteAgent = nil
        agent.stop(reason: info)
        remoteVehicle = nil
        pendingRemoteAutoConnect = nil
        lastRemoteCommand = nil
        remoteLabel = info
        if remoteRound {
            remoteRound = false
            if !discovery.isHoldingNetworkConnection && discovery.busy { discovery.stop() }
            applyLS6Mode()
        }
        refreshSoon()
    }

    private func configureRemote() {
        if remoteAgent != nil { stopRemote(); return }
        guard !finished, !discovery.busy, !joining, network == nil else { return }
        // 万能基座：固定密码首次输入存钥匙串，之后点"远程"一键连接。
        if let saved = LS6RemoteKeychain.load(), !saved.isEmpty {
            authorizeRemote(key: saved, device: nil)
            return
        }
        let sheet = UIAlertController(
            title: "远程基座 · 输入固定密码",
            message: "输入固定密码（首次输入后存钥匙串，之后点远程一键连接）。Agent 可远程扫描、选车、建链、切模式、下发参数、拉日志与停止。只回传脱敏元数据。点远程行、点横幅或切后台即停止。",
            preferredStyle: .alert)
        sheet.addTextField { field in
            field.placeholder = "固定密码"
            field.isSecureTextEntry = true
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        let authorize: (CarLinkCandidate?) -> Void = { [weak self, weak sheet] device in
            guard let self, !self.finished, self.remoteAgent == nil,
                  let key = sheet?.textFields?.first?.text?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  key.utf8.count >= 8
            else {
                self?.remoteLabel = "密码至少 8 位，请重新输入"
                self?.refreshSoon()
                return
            }
            sheet?.textFields?.first?.text = nil
            LS6RemoteKeychain.save(key)
            self.autoConnectAttempted = true
            self.pendingPIN?.clear()
            self.pendingPIN = nil
            self.remoteVehicle = device
            self.remoteCount = 0
            self.remoteRound = false
            self.remoteLastState = 0
            self.remoteLabel = "开始 · 正在连接 · 点此停止"
            let agent = LS6RemoteAgent(key: key)
            self.remoteAgent = agent
            self.wireRemoteAgent(agent)
            self.discovery.recordNetworkStep("[LS6 V13-Remote] 远程 Agent 已授权；只回传元数据，配对码不落盘不进日志")
            agent.start(in: self.view.window)
            self.refreshSoon()
        }
        sheet.addAction(UIAlertAction(title: "授权，Agent 远程扫描选车", style: .default) { _ in
            authorize(nil)
        })
        for device in displayedDevices {
            sheet.addAction(UIAlertAction(
                title: "授权并锁定 " + device.name + " · " + String(device.rssi) + " dBm",
                style: .default) { _ in authorize(device) })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(sheet, animated: true)
    }

    /// 有钥匙串密码时一键连接：直接走与弹窗授权相同的接入路径。
    private func authorizeRemote(key: String, device: CarLinkCandidate?) {
        guard !finished, remoteAgent == nil else { return }
        autoConnectAttempted = true
        pendingPIN?.clear()
        pendingPIN = nil
        remoteVehicle = device
        remoteCount = 0
        remoteRound = false
        remoteLastState = 0
        remoteLabel = "开始 · 正在连接 · 点此停止"
        let agent = LS6RemoteAgent(key: key)
        remoteAgent = agent
        wireRemoteAgent(agent)
        discovery.recordNetworkStep("[LS6-Remote] 远程基座已授权（一键连接）；只回传脱敏元数据")
        agent.start(in: view.window)
        refreshSoon()
    }

    /// 远程通道回调接线（弹窗授权与一键连接共用）。
    private func wireRemoteAgent(_ agent: LS6RemoteAgent) {
        agent.snapshotProvider = { [weak self] in self?.remoteSnapshot() ?? LS6RemoteAgent.idleSnapshot() }
        agent.eventsProvider = { [weak self] in
            Array((self?.discovery.events ?? []).suffix(20)).map(Self.redactRemoteLog)
        }
        agent.logTailProvider = { [weak self] in
            Array((self?.discovery.events ?? []).suffix(60)).map(Self.redactRemoteLog)
        }
        agent.stepInfoProvider = { [weak self] in self?.stepInfo() ?? [:] }
        agent.stuckInfoProvider = { [weak self] in self?.stuckInfo() ?? [:] }
        // 快速确认：本轮失败快速退出后，间隔 retryIntervalMs 自动重试下一轮，
        // 多轮快速撞；成功取参、步进模式、达轮次上限或用户/Agent 停止时不重试。
        discovery.onAttemptEnded = { [weak self] received in
            guard let self, self.remoteAgent != nil, self.remoteRound else { return }
            self.remoteRound = false
            self.remoteLastState = received ? 6 : 5
            guard !received, !self.stepMode, LS6RemoteParams.bool("autoRetry"),
                  self.network == nil, !self.finished,
                  self.remoteCount < LS6RemoteParams.int("maxRounds"),
                  let command = self.lastRemoteCommand else { return }
            let delay = Double(LS6RemoteParams.int("retryIntervalMs")) / 1000
            self.discovery.recordNetworkStep("[LS6-Remote] 本轮未通，\(Int(delay * 1000))ms 后自动快速重试下一轮（\(self.remoteCount)/\(LS6RemoteParams.int("maxRounds"))）")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.remoteAgent != nil, !self.discovery.busy,
                      self.network == nil, !self.finished else { return }
                // 每轮重试前重新扫描刷新候选：旧外设连必超时（实测候选
                // 年龄 88s→97s 全轮 BLE 连接超时）。扫描计入重试节奏，
                // retryIntervalMs 仍为轮间间隔。
                self.startRemoteRound(command, refreshCandidate: true)
            }
        }
        agent.onParamsApplied = { [weak self] version in
            guard let self else { return }
            self.requestControl.selectedSegmentIndex = LS6RemoteParams.int("mode") - 1
            self.applyLS6Mode()
            self.discovery.recordNetworkStep("[LS6-Remote] 参数已应用，版本=\(version)")
            self.refreshSoon()
        }
        agent.onCommand = { [weak self, weak agent] command in
            guard let self, let agent, self.remoteAgent === agent else { return }
            self.handleRemoteCommand(command)
        }
        agent.onTerminated = { [weak self, weak agent] reason in
            guard let self, let agent, self.remoteAgent === agent else { return }
            self.remoteAgent = nil
            self.remoteVehicle = nil
            self.remoteRound = false
            self.remoteLabel = reason
            self.refreshSoon()
        }
        agent.onLocalStop = { [weak self] in self?.stopRemote("已本地停止远程测试") }
        agent.onLinkText = { [weak self] text in
            // 文案稳定：只在链路类别变化时更新，不随轮询刷新闪烁。
            guard let self, self.remoteAgent != nil else { return }
            let label = "开始 · " + text + " · 点此停止"
            guard label != self.remoteLabel else { return }
            self.remoteLabel = label
            self.refreshSoon()
        }
    }

    /// 日志脱敏：抹掉 IPv4 末段与疑似长数字串（连接码），保留阶段信息。
    private static func redactRemoteLog(_ line: String) -> String {
        var out = line
        out = out.replacingOccurrences(
            of: #"(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}"#,
            with: "$1.x", options: .regularExpression)
        out = out.replacingOccurrences(
            of: #"\b\d{6}\b"#, with: "******", options: .regularExpression)
        return String(out.prefix(300))
    }

    private func remoteSnapshot() -> [String: Int] {
        var snap = LS6RemoteAgent.idleSnapshot()
        let ble = discovery.busy ? 2 : (discovery.scanning ? 1 : 0)
        snap["ble"] = discovery.isHoldingNetworkConnection ? 3 : ble
        snap["devices"] = discovery.devices.count
        snap["rssi"] = discovery.devices.map(\.rssi).max() ?? 0
        snap["candidateAgeMs"] = discovery.freshestCandidateAgeMs
        snap["mode"] = requestControl.selectedSegmentIndex + 1
        snap["round"] = remoteCount
        snap["net"] = network == nil ? 0 : 1
        snap["kind"] = discovery.requestKind
        snap["diag"] = discovery.events.count
        snap["paramsVersion"] = LS6RemoteParams.version
        snap["maxRounds"] = LS6RemoteParams.int("maxRounds")
        let stuck = stuckInfo()
        snap["stuck"] = stuck.isEmpty ? 0 : 1
        snap["stuckAgeMs"] = (stuck["ageMs"] as? Int) ?? 0
        snap["phaseAgeMs"] = discovery.phaseAgeMs
        snap["stepMode"] = stepMode ? 1 : 0
        snap["stepStage"] = stepStage
        snap["stepPaused"] = stepPaused ? 1 : 0
        snap["stageAgeMs"] = stepStageSince > 0
            ? min(3600000, max(0, Int((ProcessInfo.processInfo.systemUptime - stepStageSince) * 1000))) : 0
        if remoteRound {
            snap["state"] = discovery.busy ? 1 : remoteLastState
            snap["elapsed"] = min(120000, max(0, Int(
                (ProcessInfo.processInfo.systemUptime - remoteRoundStarted) * 1000)))
        } else {
            snap["state"] = remoteLastState
        }
        return snap
    }

    private func startRemoteRound(_ command: LS6RemoteCommand, refreshCandidate: Bool = false) {
        guard !finished, !discovery.busy, !joining, network == nil,
              discovery.bluetoothReady, remoteCount < LS6RemoteParams.int("maxRounds"),
              command.kind == 1001 || command.kind == 1002,
              (-1...5000).contains(command.delay) else { return }
        // 远程路径自动选用最新发现的候选（以最后广播时间为准），不依赖
        // 手动选中/上次选中的旧快照：重新扫描会清空外设表，旧快照 id
        // 不在表中会被判过期，哪怕新候选刚发现几秒。remoteVehicle 仅在
        // 仍对应当前外设表中的候选时才优先（Agent op4 显式选车）。
        let maxAgeMs = LS6RemoteParams.int("candidateMaxAgeSec") * 1000
        let freshestAgeMs = discovery.freshestCandidateAgeMs
        // 候选陈旧判定：重试轮强制刷新，或最新候选年龄超阈值（默认 15s）。
        // 陈旧候选不直接连——先清除 Agent 锁定、重新扫描（清空外设表），
        // 发现新鲜广播即连。实测不刷新时锁定候选年龄 88s→97s，12 轮全超时。
        if refreshCandidate || freshestAgeMs < 0 || freshestAgeMs > maxAgeMs {
            if pendingRemoteAutoConnect == nil {
                pendingRemoteAutoConnect = command
                pendingRemoteAutoDeadline = ProcessInfo.processInfo.systemUptime + 12
                remoteLastState = 7
                remoteVehicle = nil // 清除 Agent 锁定旧候选
                discovery.recordNetworkStep("[LS6-Remote] \(refreshCandidate ? "重试前" : "候选陈旧（年龄\(freshestAgeMs)ms>\(maxAgeMs)ms）")重新扫描刷新候选，发现即连")
                discovery.startScan() // 清空旧候选与外设表
                scheduleRemoteAutoConnectCheck()
            }
            return
        }
        let locked = remoteVehicle.flatMap { v in
            discovery.devices.first { $0.id == v.id && discovery.hasPeripheral($0.id)
                && (ProcessInfo.processInfo.systemUptime - $0.lastSeenAt) * 1000 <= Double(maxAgeMs) }
        }
        guard let target = locked ?? discovery.freshestCandidate else {
            // 理论不可达（上方已处理无候选）；保留兜底走扫描路径。
            if pendingRemoteAutoConnect == nil {
                pendingRemoteAutoConnect = command
                pendingRemoteAutoDeadline = ProcessInfo.processInfo.systemUptime + 12
                remoteLastState = 7
                remoteVehicle = nil
                discovery.recordNetworkStep("[LS6-Remote] 无候选，自动扫描并等待发现即连")
                discovery.startScan()
                scheduleRemoteAutoConnectCheck()
            }
            return
        }
        pendingRemoteAutoConnect = nil
        let ageMs = max(0, Int((ProcessInfo.processInfo.systemUptime - target.lastSeenAt) * 1000))
        discovery.recordNetworkStep("[LS6-Remote] 选用候选：来源=\(locked != nil ? "Agent锁定" : "最新发现")，RSSI=\(target.rssi)dBm，发现距今=\(ageMs)ms，候选总数=\(discovery.devices.count)，扫描中=\(discovery.scanning)")
        remoteVehicle = target
        lastRemoteCommand = command
        remoteCount += 1
        remoteRound = true
        remoteLastState = 1
        remoteRoundStarted = ProcessInfo.processInfo.systemUptime
        autoJoinAttempted = false
        // 本轮严格按当前模式整套参数（V9 六模式），不再被旧协议 delay
        // 写死成先请求+配置等待——那会让模式 1 也 subscribeMs=-1 不订阅，
        // 平板 Notify 回复永远收不到（实测 10.89s 超时）。
        requestControl.selectedSegmentIndex = LS6RemoteParams.int("mode") - 1
        applyLS6Mode()
        if command.delay == 4999 {
            // 旧协议兼容：显式要求先订阅顺序时才覆盖模式顺序。
            discovery.requestBeforeSubscription = false
            discovery.ls6Wait = false
        }
        discovery.recordNetworkStep("[LS6-Remote] 本轮生效：模式=" + String(LS6RemoteParams.int("mode"))
            + "，顺序=" + (discovery.requestBeforeSubscription ? "先写请求再订阅" : "先订阅再写请求")
            + "，configWait=" + String(discovery.ls6Wait)
            + "，subscribeMs=" + String(LS6RemoteParams.effectiveSubscribeMs)
            + (LS6RemoteParams.isExplicit("subscribeMs") ? "（Agent显式）" : "（模式默认）")
            + "，keepWaitingOnError10=" + String(LS6RemoteParams.effectiveKeepWaitingOnError10)
            + "，requestKind=" + String(discovery.requestKind))
        prepareConnection(target)
        if !discovery.busy {
            // 未真正发起（如候选失效）：快速重试，不等卡顿阈值。
            remoteRound = false
            remoteLastState = 7
            if !stepMode, LS6RemoteParams.bool("autoRetry"),
               remoteCount < LS6RemoteParams.int("maxRounds") {
                let delay = Double(LS6RemoteParams.int("retryIntervalMs")) / 1000
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.remoteAgent != nil, !self.discovery.busy,
                          self.network == nil, !self.finished,
                          let command = self.lastRemoteCommand else { return }
                    self.startRemoteRound(command, refreshCandidate: true)
                }
            }
        }
    }


    /// 无候选挂起期间每 0.5 秒检查：发现候选立即连接，25 秒未发现放弃。
    private func scheduleRemoteAutoConnectCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let command = self.pendingRemoteAutoConnect,
                  self.remoteAgent != nil, !self.finished else { return }
            if self.discovery.freshestCandidate != nil {
                self.pendingRemoteAutoConnect = nil
                self.discovery.recordNetworkStep("[LS6-Remote] 自动扫描已发现候选，立即连接")
                self.startRemoteRound(command)
            } else if ProcessInfo.processInfo.systemUptime >= self.pendingRemoteAutoDeadline {
                self.pendingRemoteAutoConnect = nil
                self.remoteLastState = 7
                self.remoteCount += 1 // 扫描无果也计一轮，避免无限扫描
                self.discovery.recordNetworkStep("[LS6-Remote] 自动扫描 12 秒未发现候选，本轮放弃（\(self.remoteCount)/\(LS6RemoteParams.int("maxRounds"))）")
                self.remoteAgent?.refreshNow()
                if !self.stepMode, LS6RemoteParams.bool("autoRetry"),
                   self.remoteCount < LS6RemoteParams.int("maxRounds") {
                    let delay = Double(LS6RemoteParams.int("retryIntervalMs")) / 1000
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.remoteAgent != nil, !self.discovery.busy,
                              self.network == nil, !self.finished else { return }
                        self.startRemoteRound(command, refreshCandidate: true)
                    }
                }
            } else {
                self.scheduleRemoteAutoConnectCheck()
            }
        }
    }

    // MARK: - 卡顿检测与提醒

    /// 卡顿判定：某阶段停留超过 stuckThresholdSec（默认 10s）无进展。
    /// 返回 stage/ageMs/suggestion；无卡顿返回空。建议文案稳定不闪烁，
    /// 说明卡在哪、可能需要用户手动操作什么；同时经 stuck 字段回传 Agent。
    private func stuckInfo() -> [String: Any] {
        guard remoteAgent != nil else { return [:] }
        let thresholdMs = LS6RemoteParams.int("stuckThresholdSec") * 1000
        if joining, joiningSince > 0 {
            let age = Int((ProcessInfo.processInfo.systemUptime - joiningSince) * 1000)
            if age >= thresholdMs {
                return ["stage": "wifi", "ageMs": age,
                        "suggestion": "卡在加入车机 Wi-Fi：请看车机/系统弹窗，必要时手动加入车机热点后返回"]
            }
        }
        if discovery.busy, discovery.phaseAgeMs >= thresholdMs {
            let suggestion: String
            switch discovery.phaseName {
            case "建立 BLE 连接":
                suggestion = "卡在 BLE 连接：请确认车机停在 CarLink 配对页，必要时刷新车机页面"
            case "等待车机网络参数", "订阅网络引导回复":
                suggestion = "卡在等待车机回复：请刷新车机 CarLink 页面，必要时重启 App 再点开始"
            default:
                suggestion = "卡在\(discovery.phaseName)：可能需要刷新车机页面或重启 App"
            }
            return ["stage": discovery.phaseName, "ageMs": discovery.phaseAgeMs,
                    "suggestion": suggestion]
        }
        if remoteRound, remoteRoundStarted > 0, network == nil {
            let age = Int((ProcessInfo.processInfo.systemUptime - remoteRoundStarted) * 1000)
            if age >= max(thresholdMs, 15000) {
                return ["stage": "round", "ageMs": age,
                        "suggestion": "本轮长时间无进展：可能需要刷新车机页面，或重启 App 再点开始"]
            }
        }
        return [:]
    }

    /// 本地卡顿提醒：同一卡点只提醒一次（文案稳定），解除后可再提醒。
    private func checkStuck() {
        let stuck = stuckInfo()
        let key = (stuck["stage"] as? String ?? "") + "|" + (stuck["suggestion"] as? String ?? "")
        guard key != lastStuckKey else { return }
        lastStuckKey = key
        if let suggestion = stuck["suggestion"] as? String, !suggestion.isEmpty {
            message = suggestion
            discovery.recordNetworkStep("[LS6-Remote] 卡顿提醒：\(suggestion)")
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            remoteAgent?.refreshNow()
            refreshSoon()
        }
    }

    // MARK: - 步进模式

    private func setStepStage(_ stage: Int, paused: Bool) {
        if stage != stepStage { stepStageSince = ProcessInfo.processInfo.systemUptime }
        stepStage = stage
        stepPaused = paused
    }

    private func stepInfo() -> [String: Any] {
        let names = ["idle", "scan", "ble", "wifi", "auth", "negotiating", "playing", "done"]
        let next: String
        if stepPaused && stepPendingRound != nil { next = "advance_start_round" }
        else if stepPaused && stepPendingNetwork != nil { next = "advance_join_wifi" }
        else if discovery.busy { next = "wait_or_stop_round" }
        else if network != nil { next = "auth_negotiation_in_receiver" }
        else if displayedDevices.isEmpty { next = "rescan" }
        else { next = "start_round" }
        return [
            "stepMode": stepMode, "stage": stepStage,
            "stageName": names.indices.contains(stepStage) ? names[stepStage] : "unknown",
            "paused": stepPaused, "nextAction": next,
            "stageAgeMs": stepStageSince > 0
                ? min(3600000, max(0, Int((ProcessInfo.processInfo.systemUptime - stepStageSince) * 1000))) : 0,
        ]
    }

    private func advanceStep() {
        if let pending = stepPendingRound {
            stepPendingRound = nil
            setStepStage(2, paused: false)
            discovery.recordNetworkStep("[LS6-Remote 步进] 推进：开始 BLE 建链轮次")
            startRemoteRound(pending)
        } else if let parameters = stepPendingNetwork {
            stepPendingNetwork = nil
            setStepStage(3, paused: false)
            autoJoinAttempted = true
            discovery.recordNetworkStep("[LS6-Remote 步进] 推进：加入车机 Wi-Fi")
            join(parameters)
        } else {
            discovery.recordNetworkStep("[LS6-Remote 步进] 推进指令到达，但当前无暂停边界")
            remoteAgent?.refreshNow()
        }
    }

    private func retryStep() {
        if let parameters = stepPendingNetwork {
            stepPendingNetwork = nil
            setStepStage(3, paused: false)
            autoJoinAttempted = true
            discovery.recordNetworkStep("[LS6-Remote 步进] 重试：重新加入车机 Wi-Fi")
            join(parameters)
        } else if !discovery.busy && network == nil {
            setStepStage(1, paused: false)
            discovery.stopScan()
            discovery.startScan()
            discovery.recordNetworkStep("[LS6-Remote 步进] 重试：重新扫描")
            remoteAgent?.refreshNow()
        } else {
            discovery.recordNetworkStep("[LS6-Remote 步进] 当前阶段在协议库内，无法原地重试；可停轮后重开")
            remoteAgent?.refreshNow()
        }
    }

    private func skipStep() {
        if let parameters = stepPendingNetwork {
            // 跳过自动加入：按已手动加入处理，直接取址继续。
            stepPendingNetwork = nil
            setStepStage(4, paused: false)
            discovery.recordNetworkStep("[LS6-Remote 步进] 跳过自动加入 Wi-Fi，按已加入继续取址")
            confirmManualJoin(parameters)
        } else if stepPendingRound != nil {
            stepPendingRound = nil
            setStepStage(0, paused: false)
            discovery.recordNetworkStep("[LS6-Remote 步进] 跳过排队的建链轮次")
            remoteAgent?.refreshNow()
        } else {
            discovery.recordNetworkStep("[LS6-Remote 步进] 当前阶段不可跳过")
            remoteAgent?.refreshNow()
        }
    }

    private func handleRemoteCommand(_ command: LS6RemoteCommand) {
        switch command.op {
        case 1: // 发起一轮 BLE 建链（步进模式下先暂停，等 op12 推进）
            if stepMode && !stepPaused {
                stepPendingRound = command
                setStepStage(2, paused: true)
                discovery.recordNetworkStep("[LS6-Remote 步进] 建链指令已排队，暂停等待推进")
                remoteAgent?.refreshNow()
                break
            }
            startRemoteRound(command)
        case 3: // 扫描开关
            guard !finished, !discovery.busy, network == nil else { return }
            if command.kind == 0 { discovery.stopScan() } else { discovery.startScan() }
        case 4: // 选择候选（index 缺省选信号最强）
            if displayedDevices.indices.contains(command.index) {
                remoteVehicle = displayedDevices[command.index]
            } else {
                remoteVehicle = displayedDevices.max(by: { $0.rssi < $1.rssi })
            }
        case 5: // 切换模式 1...6：写入参数仓整套同步，防下一轮/参数应用回退旧模式
            guard !discovery.busy, !joining, (1...6).contains(command.mode) else { return }
            LS6RemoteParams.apply(["mode": command.mode])
            requestControl.selectedSegmentIndex = command.mode - 1
            applyLS6Mode()
        case 6: // 诊断摘要：快照已随回传发送，日志留痕
            discovery.recordNetworkStep("[LS6 V13-Remote] Agent 拉取诊断摘要：轮次=\(remoteCount)，候选=\(displayedDevices.count)，事件=\(discovery.events.count)")
        case 7: // 停止当前轮次，保留会话（同时抑制自动重试）
            pendingRemoteAutoConnect = nil
            lastRemoteCommand = nil
            if remoteRound {
                remoteRound = false
                remoteLastState = 5
                if !discovery.isHoldingNetworkConnection && discovery.busy { discovery.stop() }
                applyLS6Mode()
            }
        case 8: // 应用参数（args.params 或 args 本身）
            let dict = command.args["params"] as? [String: Any] ?? command.args
            let version = LS6RemoteParams.apply(dict)
            requestControl.selectedSegmentIndex = LS6RemoteParams.int("mode") - 1
            applyLS6Mode()
            discovery.recordNetworkStep("[LS6-Remote] 远程参数已应用，版本=\(version)")
        case 9: // 清信任
            if let root = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("CarLinkDirect", isDirectory: true) {
                let removed = CarLinkPairingStore.clearStoredPeers(root: root)
                discovery.recordNetworkStep("[LS6-Remote] 远程清信任完成，删除=\(removed)")
            }
        case 10: // 拉日志尾部：events/logTail 随下一次回传发送
            discovery.recordNetworkStep("[LS6-Remote] Agent 拉取日志尾部")
        case 11: // 重置参数为默认
            let version = LS6RemoteParams.reset()
            requestControl.selectedSegmentIndex = LS6RemoteParams.int("mode") - 1
            applyLS6Mode()
            discovery.recordNetworkStep("[LS6-Remote] 参数已重置，版本=\(version)")
        case 12: // 步进推进下一步
            advanceStep()
        case 13: // 刷新状态：立即回传完整状态+日志尾部
            discovery.recordNetworkStep("[LS6-Remote 步进] Agent 刷新状态 stage=\(stepStage) paused=\(stepPaused)")
            remoteAgent?.refreshNow()
        case 14: // 重试当前阶段
            retryStep()
        case 15: // 跳过当前阶段（能跳的）
            skipStep()
        case 16: // 重新扫描刷新候选
            guard !finished, !discovery.busy, network == nil else { return }
            setStepStage(1, paused: false)
            discovery.stopScan()
            displayedDevices = []
            remoteVehicle = nil // 重新扫描清空外设表，旧锁定快照随之失效
            discovery.startScan()
            discovery.recordNetworkStep("[LS6-Remote 步进] 重新扫描刷新候选")
            remoteAgent?.refreshNow()
        default:
            break // 0=心跳；未知 op 只确认不执行
        }
        refreshSoon()
    }

    /// 临时失去活跃状态只记录，不据此猜测出现了蓝牙配对弹窗，也不重启等待期限。
    @objc private func becameInactive() {
        discovery.recordNetworkStep("应用即将失去活跃状态；applicationState=\(UIApplication.shared.applicationState.rawValue)，低电量模式=\(ProcessInfo.processInfo.isLowPowerModeEnabled)")
    }

    /// 复用设置页的本地日志导出；同一串行写入队列先完成已有追加，再生成此次分享的文件。
    @objc private func exportLog() {
        guard !exporting, presentedViewController == nil else { return }
        exporting = true
        navigationItem.rightBarButtonItem?.isEnabled = false
        discovery.recordNetworkStep("用户导出诊断日志")
        LocalDiagnosticLog.export { [weak self] url in
            guard let self, !self.finished else { return }
            self.exporting = false
            self.navigationItem.rightBarButtonItem?.isEnabled = true
            guard let url else {
                let alert = UIAlertController(title: "导出失败", message: "本地日志暂时无法导出，请稍后重试。", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                self.present(alert, animated: true)
                return
            }
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.popoverPresentationController?.barButtonItem = self.navigationItem.rightBarButtonItem
            self.present(sheet, animated: true)
        }
    }

    @objc private func requestChanged() {
        guard !discovery.busy, !joining else { return }
        pendingPIN?.clear()
        pendingPIN = nil
        applyLS6Mode()
        stopHandoffObservation()
        discovery.recordNetworkStep("用户选择网络请求 type=\(discovery.requestKind)；未重发当前请求")
        network = nil
        discovery.clearNetworkInformation()
        message = "已切换请求方式，请选择车机；尚未收到网络参数。"
        refreshSoon()
    }

    /// 合并同一批状态变化；保持手指按下期间的行视图和候选快照稳定。
    private func refreshSoon() {
        guard !finished, refreshTask == nil else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.refreshTask = nil
            guard !self.tableView.isTracking, !self.tableView.isDragging,
                  !self.tableView.isDecelerating,
                  !self.tableView.visibleCells.contains(where: { $0.isHighlighted }) else {
                self.refreshSoon()
                return
            }
            // 远程模式下整表刷新节流（≥2 秒一次），界面不随广播/轮询闪烁。
            let now = ProcessInfo.processInfo.systemUptime
            if self.remoteAgent != nil, now - self.lastTableReload < 2 {
                self.refreshSoon()
                return
            }
            self.lastTableReload = now
            self.displayedDevices = self.discovery.devices
            self.requestControl.isEnabled = self.remoteAgent == nil && !self.discovery.busy && !self.joining
            self.tableView.reloadData()
        }
        refreshTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: task)
    }

    /// 仅当前内存中的口令在 90 秒内可用于新操作；过期会使未完成的取址失效。
    private func expireCredentials() {
        checkStuck()
        discovery.expireNetworkInformation()
        guard network != nil, ProcessInfo.processInfo.systemUptime >= credentialDeadline else { return }
        network = nil
        pendingPIN?.clear()
        pendingPIN = nil
        attempt = UUID()
        stopHandoffObservation()
        joining = false
        pathMonitor?.cancel()
        networkTimeout?.cancel()
        message = "本轮网络参数已过期，请重新扫描并选择车机。"
        discovery.recordNetworkStep("本轮网络参数在应用内保留期已届满")
        refreshSoon()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return remoteAgent == nil ? 4 : 2
        case 1: return max(displayedDevices.count, 1)
        default: return network == nil ? 1 : 5
        }
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["连接方式", "选择你的车机", "加入协商出的网络"][section]
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0: return nil
        case 1: return "打开车机 CarLink 页面后，选择新出现的候选设备。音频蓝牙名称仅供参考，不代表已确认它与候选设备相同。"
        default: return "首次请复制密码，在系统 Wi-Fi 加入这里显示的网络，再返回确认。同一车机、同名网络已记住后，返回应用可自动继续；网络变更仍需确认。随后自动尝试已保存的配对记录，车机要求时才输入连接码。Powered by OpenXPlay."
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if indexPath.section == 0 {
            // 远程模式：模式与扫描由 Agent 自动处理，不让用户手动选；
            // 只显示状态与「开始」入口。唯一需用户输入的是连接码弹窗。
            if remoteAgent != nil {
                if indexPath.row == 0 {
                    cell.textLabel?.text = message
                } else {
                    cell.textLabel?.text = remoteLabel
                    cell.textLabel?.textColor = .systemRed
                    cell.detailTextLabel?.text = "模式与扫描已自动处理 · 出现连接码时请填入 · 点此停止"
                }
                return cell
            }
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = "模式 " + String(requestControl.selectedSegmentIndex + 1)
                cell.detailTextLabel?.text = modeLabels[max(0, requestControl.selectedSegmentIndex)]
                cell.detailTextLabel?.numberOfLines = 0
                requestControl.sizeToFit()
                cell.accessoryView = requestControl
            case 1: cell.textLabel?.text = discovery.scanning ? "停止扫描" : "扫描车机"; cell.textLabel?.textColor = .systemBlue
            case 2: cell.textLabel?.text = discovery.status
            case 3:
                cell.textLabel?.text = remoteLabel
                cell.textLabel?.textColor = remoteAgent == nil ? .systemBlue : .systemRed
                cell.detailTextLabel?.text = "点开始后模式与扫描自动处理，只需在出现时填连接码"
            default: break
            }
        } else if indexPath.section == 1 {
            if displayedDevices.isEmpty { cell.textLabel?.text = "尚未发现车机" }
            else {
                let candidate = displayedDevices[indexPath.row]
                cell.textLabel?.text = candidate.name
                cell.detailTextLabel?.text = "信号 \(candidate.rssi) dBm · 点击请求连接"
                if let name = currentAudioBluetoothName {
                    cell.detailTextLabel?.text?.append("\n当前音频蓝牙：\(name)（辅助信息）")
                }
            }
        } else if let network {
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = network.ssid
                cell.detailTextLabel?.text = "车机回应类型 \(network.kind) · \(network.frequencyMHz) MHz · 配对端口 \(network.port == 0 ? 57209 : network.port)"
            case 1: cell.textLabel?.text = provisioningAllowsAutoJoin == false ? "当前签名需手动加入 Wi-Fi" : "申请加入车机网络"
            case 2: cell.textLabel?.text = "复制连接密码"
            case 3: cell.textLabel?.text = "确认已加入本页 Wi-Fi 并继续"
            default: cell.textLabel?.text = message
            }
            if (1...3).contains(indexPath.row) { cell.textLabel?.textColor = indexPath.row == 1 && provisioningAllowsAutoJoin == false ? .secondaryLabel : .systemBlue }
        } else { cell.textLabel?.text = message }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        expireCredentials()
        if indexPath.section == 0 && indexPath.row == (remoteAgent == nil ? 3 : 1) {
            configureRemote(); return
        }
        guard !finished, !joining, remoteAgent == nil else { return }
        if indexPath.section == 0 && indexPath.row == 1 {
            guard !discovery.busy else { return }
            stopHandoffObservation()
            network = nil
            pendingPIN?.clear()
            pendingPIN = nil
            autoJoinAttempted = false
            if discovery.scanning {
                discovery.stopScan()
                message = "扫描已停止，可点击列表中的车机；尚未收到网络参数。"
            } else {
                message = "正在发现车机。出现设备后请点击该行，发起蓝牙连接。"
                discovery.startScan()
            }
        } else if indexPath.section == 1 && displayedDevices.indices.contains(indexPath.row) {
            guard !discovery.busy else {
                discovery.recordNetworkStep("忽略重复设备点击：上一轮仍在连接或保持 BLE，保留本轮 Wi-Fi 参数和网络观察")
                refreshSoon()
                return
            }
            stopHandoffObservation()
            network = nil
            autoJoinAttempted = false
            autoConnectAttempted = true
            message = "已点击设备，正在准备蓝牙连接；网络参数尚未取得。"
            prepareConnection(displayedDevices[indexPath.row])
        } else if indexPath.section == 2, let network {
            switch indexPath.row {
            case 1: if provisioningAllowsAutoJoin != false { join(network) }
            case 2:
                if let monitor = handoffMonitor { recordHandoff(monitor.currentPath, context: "复制密码前采样", force: true) }
                discovery.recordNetworkStep("用户复制临时 Wi-Fi 口令；未记录口令内容")
                // 仅在用户点击时复制口令，并限制为当前设备和 60 秒，防止通用剪贴板传播。
                UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: network.passphrase]], options: [
                    .localOnly: true, .expirationDate: Date().addingTimeInterval(60)
                ])
                message = "密码已复制，请在系统 Wi-Fi 中连接 \(network.ssid)。"
            case 3: confirmManualJoin(network)
            default: break
            }
        }
        refreshSoon()
    }

    /// 用户发起的系统热点加入请求；不打印 NSError 描述，避免第三方错误中包含口令。
    private func join(_ network: CarLinkNetworkBootstrap) {
        guard provisioningAllowsAutoJoin != false else {
            discovery.recordNetworkStep("未发起自动入网：签名描述文件未授予 Hotspot Configuration；等待手动加入协商网络")
            message = "当前签名没有自动加入权限。请复制密码，手动加入本页 Wi-Fi，返回后立即点击“确认已加入本页 Wi-Fi 并继续”。"
            refreshSoon()
            return
        }
        discovery.recordNetworkStep("用户申请系统加入车机协商出的网络；未记录 SSID 或口令")
        let token = UUID()
        attempt = token
        joining = true
        joiningSince = ProcessInfo.processInfo.systemUptime
        message = "正在请求系统加入车机网络，请处理 iOS 的连接提示。"
        let configuration = NEHotspotConfiguration(ssid: network.ssid, passphrase: network.passphrase, isWEP: false)
        // 去系统设置或暂时后台时也保留已加入的网络；临时加入在后台超过 15 秒后会断开。
        // 改为系统保存一天的配置，不因本 App 退到后台而触发该临时连接清理规则。
        configuration.joinOnce = false
        configuration.lifeTimeInDays = 1
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.attempt == token, !self.finished else { return }
                let failure = error as NSError?
                if let failure, !(failure.domain == NEHotspotConfigurationErrorDomain && failure.code == NEHotspotConfigurationError.alreadyAssociated.rawValue) {
                    let domain = failure.domain == NEHotspotConfigurationErrorDomain ? "NEHotspotConfigurationErrorDomain" : "其他系统错误域"
                    self.discovery.recordNetworkStep("系统加入网络未完成；错误域=\(domain)，错误码=\(failure.code)")
                    self.joining = false
                    self.message = "系统未完成加入（错误码 \(failure.code)）。请手动加入本页协商出的网络，返回后立即确认；该错误本身不能确定是权限还是系统配置原因。"
                    self.refreshSoon()
                    return
                }
                self.readNetwork(network, token: token)
            }
        }
        refreshSoon()
    }

    private func confirmManualJoin(_ network: CarLinkNetworkBootstrap) {
        expireCredentials()
        guard self.network != nil, !finished else { return }
        attempt = UUID()
        joining = true
        discovery.recordNetworkStep("用户点击确认已加入本页 Wi-Fi 并继续；无法读取 SSID 时依赖本次用户确认")
        if let monitor = handoffMonitor { recordHandoff(monitor.currentPath, context: "确认加入时采样", force: true) }
        readNetwork(network, token: attempt)
    }

    private func startHandoffObservation(replyKind: Int) {
        stopHandoffObservation()
        let generation = handoffGeneration
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        handoffMonitor = monitor
        discovery.recordNetworkStep("开始网络交接观察；本轮请求类型=\(discovery.requestKind)，回复类型=\(replyKind)；不自动加入或确认网络")
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, !self.finished, self.handoffGeneration == generation else { return }
            self.recordHandoff(path, context: "路由回调", force: false)
        }
        monitor.start(queue: .main)
    }

    private func stopHandoffObservation() {
        handoffGeneration = UUID()
        handoffMonitor?.cancel()
        handoffMonitor = nil
        handoffSnapshot = ""
    }

    private func recordHandoff(_ path: Network.NWPath, context: String, force: Bool) {
        let gateways = path.gateways.map { String(describing: $0) }.joined(separator: ",")
        let snapshot = "path=\(path.status)，本机IPv4=\(ReceiverConfiguration.wifiIPv4Address() ?? "无")，网关=[\(gateways)]，DNS=\(path.supportsDNS)，IPv4可用=\(path.supportsIPv4)，IPv6可用=\(path.supportsIPv6)，昂贵=\(path.isExpensive)，受限=\(path.isConstrained)，App状态=\(UIApplication.shared.applicationState.rawValue)，BLE仍保持=\(discovery.isHoldingNetworkConnection)"
        guard force || snapshot != handoffSnapshot else { return }
        handoffSnapshot = snapshot
        discovery.recordNetworkStep("[网络交接观察] \(context)：\(snapshot)；路由为系统观察值，不单独证明车机热点关闭原因")
    }

    /// 在加入完成后新建 Wi-Fi 路由监听，避免沿用旧热点的缓存网关；超时使用单调时钟。
    private func readNetwork(_ network: CarLinkNetworkBootstrap, token: UUID) {
        pathMonitor?.cancel()
        networkTimeout?.cancel()
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        pathMonitor = monitor
        lastPathSummary = nil
        message = "等待新网络分配 IPv4 地址。"
        discovery.recordNetworkStep("开始读取当前 Wi-Fi 的 IPv4 地址与网关")
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.attempt == token, !self.finished else { return }
            let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
            let summary = "Wi-Fi 路由状态=\(path.status)，接口=[\(interfaces)]，昂贵网络=\(path.isExpensive)，受限网络=\(path.isConstrained)，DNS=\(path.supportsDNS)，IPv4=\(ReceiverConfiguration.wifiIPv4Address() ?? "无")"
            if self.lastPathSummary != summary {
                self.lastPathSummary = summary
                self.discovery.recordNetworkStep(summary)
            }
            guard path.status == .satisfied, let local = ReceiverConfiguration.wifiIPv4Address() else { return }
            let gateway = path.gateways.compactMap { endpoint -> String? in
                if case .hostPort(host: .ipv4(let address), port: _) = endpoint { return String(describing: address) }
                return nil
            }.first
            self.discovery.recordNetworkStep("当前取址网关=\(gateway ?? "无 IPv4 网关")；本机 IPv4=\(local)")
            guard let gateway, gateway != local, ReceiverConfiguration.validCarLinkAddress(gateway) else { return }
            // 保留短暂二次核对，避免旧地址交接；不再固定等待 1.5 秒消耗实车观察到的约 20 秒建链窗口。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.attempt == token, !self.finished,
                      ReceiverConfiguration.wifiIPv4Address() == local,
                      monitor.currentPath.status == .satisfied,
                      monitor.currentPath.gateways.contains(where: { endpoint in
                          if case .hostPort(host: .ipv4(let address), port: _) = endpoint { return String(describing: address) == gateway }
                          return false
                      }) else { return }
                self.discovery.recordNetworkStep("网络取址完成；尚未验证 CarLink 配对、MFi 或画面")
                self.remoteAgent?.transferToHandoff()
                self.remoteAgent = nil
                self.finished = true
                self.stopHandoffObservation()
                monitor.cancel()
                self.networkTimeout?.cancel()
                self.expiryTimer?.invalidate()
                // Wi-Fi 已取址仍不等于 CarLink 配对完成；把 BLE 管理器交给主界面，避免随建链页销毁断开。
                self.discovery.recordNetworkStep("网络取址结果交接给主界面；BLE 保持中=\(self.discovery.isHoldingNetworkConnection)，尚未主动取消")
                self.network = nil
                let result = CarLinkPreparedNetwork(bootstrap: network, localAddress: local,
                    headUnitAddress: gateway, port: network.pairingPort, bootstrapConnection: self.discovery,
                    pendingPIN: self.pendingPIN)
                self.pendingPIN = nil
                // 先结束当前模态转场，再把结果交回本 App 主界面，避免在关闭中的导航控制器上呈现。
                let completion = self.onPrepared
                self.dismiss(animated: true) { completion?(result) }
            }
        }
        monitor.start(queue: .main)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.attempt == token, !self.finished else { return }
            monitor.cancel()
            self.joining = false
            let limit = LS6RemoteParams.int("wifiJoinTimeoutSec")
            self.discovery.recordNetworkStep("读取网络地址超时：\(limit) 秒内未取得有效 IPv4 网关")
            self.message = "\(limit) 秒内未取得有效 IPv4 网关，尚未进入 CarLink 配对。请核对系统 Wi-Fi 或重新发起蓝牙建链。"
            self.refreshSoon()
        }
        networkTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(LS6RemoteParams.int("wifiJoinTimeoutSec")), execute: timeout)
        refreshSoon()
    }

    /// 只读当前音频路由，不改变音频会话；名称不能作为 BLE 外设或 CarLink 身份的认证依据。
    private var currentAudioBluetoothName: String? {
        let types: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        return AVAudioSession.sharedInstance().currentRoute.outputs.first { types.contains($0.portType) }?.portName
    }
}

import Foundation

/// 万能远程基座参数仓（ls6-remote-agent 分支）。
///
/// Agent 经协议 v2 下发任意参数字典（int/bool/string），本仓合并、校验已知键
/// 范围、保存未知键、持久化到 UserDefaults，重启保留；回传已应用版本号。
/// 已知键副作用：写 Documents/LS6.json（BLE 计划）、UserDefaults 模式/连接码
/// 开关、setenv 供 Rust 协议库读取协商超时与拨号开关。调参不再需要重打包。
enum LS6RemoteParams {
    private static let storeKey = "ls6RemoteParamsJSON"
    private static let versionKey = "ls6RemoteParamsVersion"

    /// 已知键默认值与范围（int 键）。bool/string 键见 boolDefaults。
    static let intDefaults: [String: Int] = [
        "mode": 3, "subscribeMs": -1, "bootstrapTimeoutSec": 12,
        "bleConnectTimeoutSec": 8, "replyTimeoutSec": 10,
        "wifiJoinTimeoutSec": 20, "retryIntervalMs": 1000,
        "stuckThresholdSec": 10, "candidateMaxAgeSec": 15,
        "requestKind": 1002, "comparisonDelayMs": -1,
        "negotiationTimeoutSec": 30, "dialDelaySec": 3,
        "canvasWidth": 1280, "canvasHeight": 640, "canvasFps": 30,
        "logVerbose": 1, "sessionLimitSec": 1200, "maxRounds": 12,
        "pollIntervalMs": 1000,
    ]
    static let intRanges: [String: ClosedRange<Int>] = [
        "mode": 1...6, "subscribeMs": -1...5000, "bootstrapTimeoutSec": 5...60,
        "bleConnectTimeoutSec": 3...30, "replyTimeoutSec": 3...30,
        "wifiJoinTimeoutSec": 10...60, "retryIntervalMs": 200...10000,
        "stuckThresholdSec": 5...60, "candidateMaxAgeSec": 3...60,
        "requestKind": 1001...1002, "comparisonDelayMs": -1...5000,
        "negotiationTimeoutSec": 5...120, "dialDelaySec": 0...30,
        "canvasWidth": 640...2560, "canvasHeight": 360...1600, "canvasFps": 15...60,
        "logVerbose": 0...2, "sessionLimitSec": 60...3600, "maxRounds": 1...20,
        "pollIntervalMs": 500...5000,
    ]
    static let boolDefaults: [String: Bool] = [
        "keepWaitingOnError10": true, "askPin": false,
        "dialEnabled": true, "audioEnabled": false, "stepMode": false,
        "autoRetry": true,
    ]

    /// V9 六模式定义（唯一真相源）：远程切模式必须整套同步，
    /// 不能只改模式号、残留上一模式的 subscribeMs/顺序。
    /// 1/2 先订阅，3/4 先写请求后立即订阅，5/6 先写后按 subscribeMs
    /// 配置实验（-1 不订阅、0 立即、1–5000 延迟）；单数热点 1002、双数直连 1001。
    struct ModeSpec {
        let requestKind: Int
        let requestBeforeSubscription: Bool
        let configWait: Bool // ls6Wait：订阅时机由 subscribeMs 决定（模式 5/6）
        let subscribeMs: Int
        let keepWaitingOnError10: Bool
    }
    static func modeSpec(_ mode: Int) -> ModeSpec {
        switch mode {
        case 1: return ModeSpec(requestKind: 1002, requestBeforeSubscription: false, configWait: false, subscribeMs: 0, keepWaitingOnError10: false)
        case 2: return ModeSpec(requestKind: 1001, requestBeforeSubscription: false, configWait: false, subscribeMs: 0, keepWaitingOnError10: false)
        case 3: return ModeSpec(requestKind: 1002, requestBeforeSubscription: true, configWait: false, subscribeMs: 0, keepWaitingOnError10: true)
        case 4: return ModeSpec(requestKind: 1001, requestBeforeSubscription: true, configWait: false, subscribeMs: 0, keepWaitingOnError10: true)
        case 5: return ModeSpec(requestKind: 1002, requestBeforeSubscription: true, configWait: true, subscribeMs: -1, keepWaitingOnError10: true)
        default: return ModeSpec(requestKind: 1001, requestBeforeSubscription: true, configWait: true, subscribeMs: -1, keepWaitingOnError10: true)
        }
    }
    /// Agent 是否显式下发过该键（参数仓只存显式值，默认值不在仓内）。
    /// 显式值优先于模式默认；切模式不清除显式值，日志会注明来源。
    static func isExplicit(_ key: String) -> Bool { all[key] != nil }
    static var effectiveSubscribeMs: Int {
        isExplicit("subscribeMs") ? int("subscribeMs") : modeSpec(int("mode")).subscribeMs
    }
    static var effectiveKeepWaitingOnError10: Bool {
        isExplicit("keepWaitingOnError10") ? bool("keepWaitingOnError10")
            : modeSpec(int("mode")).keepWaitingOnError10
    }
    static var effectiveRequestKind: Int {
        isExplicit("requestKind") ? int("requestKind") : modeSpec(int("mode")).requestKind
    }

    static var version: Int { UserDefaults.standard.integer(forKey: versionKey) }

    static var all: [String: Any] {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    static func int(_ key: String) -> Int {
        if let n = all[key] as? NSNumber { return n.intValue }
        return intDefaults[key] ?? 0
    }

    static func bool(_ key: String) -> Bool {
        if let n = all[key] as? NSNumber { return n.boolValue }
        return boolDefaults[key] ?? false
    }

    /// 合并下发参数：已知 int 键钳制范围，bool 键转布尔，未知键原样保存。
    /// 返回新版本号。serverVersion 存在时以服务端版本为准（单调）。
    @discardableResult
    static func apply(_ incoming: [String: Any], serverVersion: Int? = nil) -> Int {
        var merged = all
        for (key, value) in incoming {
            if value is NSNull {
                merged.removeValue(forKey: key) // null 删除显式值，恢复模式默认
            } else if let range = intRanges[key], let n = value as? NSNumber {
                merged[key] = min(range.upperBound, max(range.lowerBound, n.intValue))
            } else if boolDefaults[key] != nil, let n = value as? NSNumber {
                merged[key] = n.boolValue
            } else if value is NSNumber || value is String {
                merged[key] = value
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: merged) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
        let next = max(version + 1, serverVersion ?? 0)
        UserDefaults.standard.set(next, forKey: versionKey)
        sideEffects()
        return next
    }

    /// 本地 UI 切模式时同步参数仓 mode（不 bump 版本），保证
    /// effective* 与界面模式一致，不残留旧模式有效值。
    static func syncMode(_ mode: Int) {
        guard int("mode") != mode else { return }
        var merged = all
        merged["mode"] = mode
        if let data = try? JSONSerialization.data(withJSONObject: merged) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }

    @discardableResult
    static func reset() -> Int {
        UserDefaults.standard.removeObject(forKey: storeKey)
        let next = version + 1
        UserDefaults.standard.set(next, forKey: versionKey)
        sideEffects()
        return next
    }

    /// 参数生效通道：LS6.json / UserDefaults / 环境变量（Rust 协议库读取）。
    static func sideEffects() {
        let plan: [String: Any] = [
            // 写有效值（显式优先、否则模式默认）：切模式后 LS6.json
            // 立即整套同步，不残留上一模式的 subscribeMs=-1。
            "subscribeMs": effectiveSubscribeMs,
            "keepWaitingOnError10": effectiveKeepWaitingOnError10,
            "timeoutSeconds": int("bootstrapTimeoutSec"),
            "bleConnectTimeoutSeconds": int("bleConnectTimeoutSec"),
            "replyTimeoutSeconds": int("replyTimeoutSec"),
        ]
        if let dir = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true),
           let data = try? JSONSerialization.data(
            withJSONObject: plan, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("LS6.json"), options: .atomic)
        }
        UserDefaults.standard.set(bool("askPin"), forKey: "ls6AskPin")
        UserDefaults.standard.set(int("mode") - 1, forKey: "ls6ModeIndex")
        setenv("LS6_NEG_TIMEOUT_SECS", String(int("negotiationTimeoutSec")), 1)
        setenv("LS6_DIAL_ENABLED", bool("dialEnabled") ? "1" : "0", 1)
        setenv("LS6_DIAL_DELAY_SECS", String(int("dialDelaySec")), 1)
        setenv("LS6_LOG_VERBOSE", String(int("logVerbose")), 1)
    }
}

/// 固定远程密码钥匙串存取：首次输入后保存，之后点"远程"一键连接。
/// 密码不进仓库、不进日志、不落 UserDefaults。
enum LS6RemoteKeychain {
    private static let service = "ls6.remote.agent"
    private static let account = "bridge-password"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ password: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

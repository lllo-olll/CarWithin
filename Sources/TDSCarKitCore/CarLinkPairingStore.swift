import Foundation

/// 以用户选中的 CoreBluetooth 标识隔离本地车机记录；真正的身份仍由协议公钥校验确认。
public enum CarLinkPairingStore {
    /// 沿用目录准备与历史候选迁移，仅决定是否提前询问连接码；存在记录不代表认证成功。
    public static func hasStoredPeer(root: URL, vehicleID: UUID) -> Bool {
        guard let location = try? directory(root: root, vehicleID: vehicleID),
              let bytes = try? Data(contentsOf: location.appendingPathComponent("peer.bin")) else { return false }
        return bytes.count == 64
    }

    /// LS6 V10：清除全部本地车机信任候选（peer 公钥记录），强制下次走连接码配对。
    /// 只删 peer 记录，不动本机 identity；返回删除的记录数。删除后 directory() 的
    /// 历史迁移也不会再补回，因为旧的 peer-*.bin 一并清除。
    @discardableResult
    public static func clearStoredPeers(root: URL) -> Int {
        let files = FileManager.default
        var removed = 0
        func remove(_ url: URL) {
            if files.fileExists(atPath: url.path), (try? files.removeItem(at: url)) != nil { removed += 1 }
        }
        // 旧版按 IP 存储的历史候选
        if let entries = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix("peer-") && entry.pathExtension == "bin" {
                remove(entry)
            }
        }
        remove(root.appendingPathComponent("peer.bin"))
        // 按车机标识隔离的记录
        let vehicles = root.appendingPathComponent("vehicles", isDirectory: true)
        if let dirs = try? files.contentsOfDirectory(at: vehicles, includingPropertiesForKeys: nil) {
            for dir in dirs {
                remove(dir.appendingPathComponent("peer.bin"))
                remove(dir.appendingPathComponent("peer.migrated"))
            }
        }
        return removed
    }

    /// 没有车机标识时保留旧的按 IP 存储方式；有标识时返回独立目录，不保存连接码。
    public static func directory(root: URL, vehicleID: UUID?) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard let vehicleID else { return root }
        let result = root.appendingPathComponent("vehicles", isDirectory: true)
            .appendingPathComponent(vehicleID.uuidString.lowercased(), isDirectory: true)
        try files.createDirectory(at: result, withIntermediateDirectories: true)
        let identity = root.appendingPathComponent("identity.bin")
        let destination = result.appendingPathComponent("identity.bin")
        if files.fileExists(atPath: identity.path), !files.fileExists(atPath: destination.path) {
            try files.copyItem(at: identity, to: destination)
        }
        return result
    }

    /// LS6 V13：准备车机目录并在 per-vehicle 信任为空时迁移一次历史全局 peer。
    /// 全局记录没有身份元数据，无法与广播身份匹配核对；防污染靠标记文件：
    /// 迁移后写 peer.migrated，认证成功 confirmMigratedPeer 保留，
    /// 认证失败 discardMigratedPeer 删除该车机目录的迁移信任。
    /// 快速认证被拒时协议库自动降级完整认证（V11 补丁），不会卡死。
    public static func prepareDirectory(root: URL, vehicleID: UUID?)
        throws -> (directory: URL, migratedLegacyPeer: Bool) {
        let result = try directory(root: root, vehicleID: vehicleID)
        guard vehicleID != nil else { return (result, false) }
        let files = FileManager.default
        let destination = result.appendingPathComponent("peer.bin")
        guard !files.fileExists(atPath: destination.path) else { return (result, false) }
        var legacy = root.appendingPathComponent("peer.bin")
        if !files.fileExists(atPath: legacy.path) {
            // 旧版按 IP 存储：仅当只有一个候选时才迁移，避免多接收端混淆。
            let candidates = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?
                .filter { $0.lastPathComponent.hasPrefix("peer-") && $0.pathExtension == "bin" } ?? []
            guard candidates.count == 1 else { return (result, false) }
            legacy = candidates[0]
        }
        guard let bytes = try? Data(contentsOf: legacy), bytes.count == 64 else { return (result, false) }
        try bytes.write(to: destination, options: .atomic)
        try Data().write(to: result.appendingPathComponent("peer.migrated"), options: .atomic)
        return (result, true)
    }

    /// 迁移信任经认证成功确认：去掉标记，之后按正常 per-vehicle 信任对待。
    public static func confirmMigratedPeer(directory: URL) {
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent("peer.migrated"))
    }

    /// 认证失败且信任来自迁移：删除迁移的 peer 与标记，防止污染其他接收端。
    /// 返回是否真的删除了迁移信任。
    @discardableResult
    public static func discardMigratedPeer(directory: URL) -> Bool {
        let files = FileManager.default
        let marker = directory.appendingPathComponent("peer.migrated")
        guard files.fileExists(atPath: marker.path) else { return false }
        try? files.removeItem(at: directory.appendingPathComponent("peer.bin"))
        try? files.removeItem(at: marker)
        return true
    }
}

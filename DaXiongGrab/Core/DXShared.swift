import Foundation
import Darwin

/// 共享存储入口：主 App 与 VPN 隧道扩展（Network Extension）通过 App Group 容器共享状态、授权与日志。
/// 未签名 / 签名未包含 App Group 权限时自动回退到本沙盒目录（主 App 仍可正常使用，隧道无法读到主 App 数据时会在日志中提示）。
enum DXShared {
    static let appGroupID = "group.com.qianggou.zhushou.ios"
    /// 主 App 固定 Bundle ID（扩展进程里 Bundle.main.bundleIdentifier 是扩展 ID，设备码 / 授权不能依赖它）
    static let mainBundleID = "com.qianggou.zhushou.ios"

    /// 是否真正拿到了 App Group 共享容器
    static let isAppGroupAvailable: Bool = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil

    static let containerURL: URL = {
        let fm = FileManager.default
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return group
        }
        // 回退：Application Support/DaXiongShared（同一进程内可读写；扩展进程为各自沙盒）
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("DaXiongShared", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let logsDirectory: URL = {
        let dir = containerURL.appendingPathComponent("SharedLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let stateDirectory: URL = {
        let dir = containerURL.appendingPathComponent("State", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let defaults: UserDefaults = UserDefaults(suiteName: appGroupID) ?? .standard

    private static var migrated = false

    /// 把旧版本存在 UserDefaults.standard 的关键配置迁移到共享 UserDefaults（只迁一次，不覆盖已有值）
    static func migrateIfNeeded() {
        guard !migrated else { return }
        migrated = true
        guard isAppGroupAvailable, let shared = UserDefaults(suiteName: appGroupID) else { return }
        let standard = UserDefaults.standard
        let keys = [
            LicenseConfig.storeKey,
            LicenseConfig.deviceFallbackKey,
            LicenseConfig.cfgCustomURLKey,
            LicenseConfig.cfgLastGoodKey,
            LicenseConfig.reportKey,
            "dx_clock_offset_ms",
        ]
        for k in keys {
            if shared.object(forKey: k) == nil, let v = standard.object(forKey: k) {
                shared.set(v, forKey: k)
            }
        }
        shared.synchronize()
    }

    static func stateURL(_ name: String) -> URL {
        migrateIfNeeded()
        let url = stateDirectory.appendingPathComponent(name)
        // 旧版状态在 Documents 下：首次使用时复制到共享目录
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path),
           let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let old = docs.appendingPathComponent(name)
            if fm.fileExists(atPath: old.path) {
                try? fm.copyItem(at: old, to: url)
            }
        }
        return url
    }

    private static func lockURL(_ forURL: URL) -> URL {
        forURL.deletingLastPathComponent().appendingPathComponent(".\(forURL.lastPathComponent).lock")
    }

    /// 跨进程文件锁 + 原子写（主 App 与扩展可能同时写状态）
    static func writeData(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = lockURL(url)
        let fd = open(lock.path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer {
            if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? data.write(to: url, options: .atomic)
            try? fm.removeItem(at: tmp)
        }
    }

    static func readData(_ url: URL) -> Data? {
        try? Data(contentsOf: url)
    }

    /// 文件指纹（修改时间 + 大小），用于判断是否被另一进程更新
    static func fileStamp(_ url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              let date = attrs[.modificationDate] as? Date else { return "" }
        return String(format: "%.3f-%d", date.timeIntervalSince1970, size)
    }
}

/// 隧道接管状态：VPN 隧道扩展连接期间，由扩展进程统一执行定时任务，主 App 不重复启动等待任务。
@MainActor
enum DXTunnelMode {
    #if TUNNEL_EXTENSION
    /// 扩展进程自身就是执行者，永远不跳过调度
    static var isTakeover: Bool { false }
    static var isExtension: Bool { true }
    #else
    /// 主 App：VPN 开关开启且隧道处于已连接 / 连接中时视为扩展接管
    static var isTakeover: Bool {
        DXStore.shared.vpnTunnelEnabled && DXVPNTunnelManager.shared.isTakeoverConnected
    }
    static var isExtension: Bool { false }
    #endif
}

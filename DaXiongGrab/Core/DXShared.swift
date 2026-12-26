import Foundation
import Darwin

/// 共享存储入口：主 App 与 VPN 隧道扩展（Network Extension）通过 App Group 容器共享状态、授权与日志。
/// 按「全能签」证书实际授予的 App Group 逐个探测可写容器（与参考工程 ios/Shared/ProbeStore.swift 实测方案一致）：
/// group.c24165f29e30909e.1 ~ .5，取第一个能写入测试文件的容器；都没有时回退到本沙盒 Application Support。
enum DXShared {
    /// 固定兜底候选：与全能签证书常见 App Group 逐字符一致；末尾保留自定义签名的旧组名
    private static let fallbackGroupIDs: [String] = [
        "group.c24165f29e30909e.1",
        "group.c24165f29e30909e.2",
        "group.c24165f29e30909e.3",
        "group.c24165f29e30909e.4",
        "group.c24165f29e30909e.5",
        "group.com.qianggou.zhushou.ios"
    ]

    /// 运行时签名 entitlements 里的 App Group（换签名证书后组名会变，如其他签名工具授权的是别的 group）
    private static func runtimeEntitlementGroupIDs() -> [String] {
        guard let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return [] }
        defer { dlclose(h) }
        typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias CopyFn = @convention(c) (CFTypeRef?, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?
        guard let cs = dlsym(h, "SecTaskCreateFromSelf"),
              let cv = dlsym(h, "SecTaskCopyValueForEntitlement") else { return [] }
        let create = unsafeBitCast(cs, to: CreateFn.self)
        let copy = unsafeBitCast(cv, to: CopyFn.self)
        guard let task = create(nil)?.takeRetainedValue(),
              let value = copy(task, "com.apple.security.application-groups" as CFString, nil)?.takeRetainedValue() else { return [] }
        return (value as? [String]) ?? []
    }

    /// embedded.mobileprovision 里签名实际授予的 App Group 列表（重签时签名工具会写入证书对应的组）
    private static func provisionEntitlementGroupIDs() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else { return [] }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let pd = xml.data(using: .utf8),
              let plist = (try? PropertyListSerialization.propertyList(from: pd, options: [], format: nil)) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let groups = ent["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups
    }

    /// 与全能签证书实际授予的 App Group 逐字符一致；末尾保留自定义签名的旧组名作兜底。
    /// 优先采用当前签名真实授予的组（其他证书签名时组名不同也能命中），再退回固定候选。
    static let candidateGroupIDs: [String] = {
        var ids: [String] = []
        let discovered = runtimeEntitlementGroupIDs() + provisionEntitlementGroupIDs()
        for id in discovered + fallbackGroupIDs where !id.isEmpty && !ids.contains(id) {
            ids.append(id)
        }
        return ids
    }()
    /// 主 App 固定 Bundle ID（扩展进程里 Bundle.main.bundleIdentifier 是扩展 ID，设备码 / 授权不能依赖它）
    static let mainBundleID = "com.qianggou.zhushou.ios"
    static let legacyGroupID = "group.com.qianggou.zhushou.ios"

    /// 逐个探测：容器存在且能写入 .group-write-test 才算可用（结果只算一次并缓存）
    private static let activeGroup: (id: String, url: URL)? = {
        let fm = FileManager.default
        for id in candidateGroupIDs {
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id) else { continue }
            let probe = url.appendingPathComponent(".group-write-test-\(getpid())")
            do {
                try Data("ok".utf8).write(to: probe, options: .atomic)
                try? fm.removeItem(at: probe)
                return (id, url)
            } catch {
                continue
            }
        }
        return nil
    }()

    /// 当前实际可用的 App Group ID（不可用时为空串）
    static var appGroupID: String { activeGroup?.id ?? "" }
    static var activeGroupID: String? { activeGroup?.id }

    /// 是否真正拿到了可写的 App Group 共享容器
    static let isAppGroupAvailable: Bool = activeGroup != nil

    static let containerURL: URL = {
        let fm = FileManager.default
        if let group = activeGroup {
            return group.url
        }
        // 回退：Application Support/DaXiongShared（同一进程内可读写；扩展进程为各自沙盒）
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("DaXiongShared", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let logsDirectory: URL = {
        let fm = FileManager.default
        let dir = containerURL.appendingPathComponent("SharedLogs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // 旧版本日志迁移：从本沙盒回退目录 / 旧共享组目录首次复制到当前容器
        if activeGroup != nil {
            var legacyDirs: [URL] = []
            if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                legacyDirs.append(base.appendingPathComponent("DaXiongShared/SharedLogs", isDirectory: true))
            }
            if let old = fm.containerURL(forSecurityApplicationGroupIdentifier: legacyGroupID),
               old.path != containerURL.path {
                legacyDirs.append(old.appendingPathComponent("SharedLogs", isDirectory: true))
            }
            for oldDir in legacyDirs {
                guard let names = try? fm.contentsOfDirectory(atPath: oldDir.path) else { continue }
                for name in names where name.hasSuffix(".log") {
                    let dst = dir.appendingPathComponent(name)
                    let src = oldDir.appendingPathComponent(name)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: src, to: dst)
                    }
                }
            }
        }
        return dir
    }()

    static let stateDirectory: URL = {
        let dir = containerURL.appendingPathComponent("State", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let defaults: UserDefaults = {
        if let id = activeGroup?.id, let d = UserDefaults(suiteName: id) {
            return d
        }
        return .standard
    }()

    private static var migrated = false

    /// 把旧版本存在 UserDefaults.standard（或旧共享组）的关键配置迁移到当前共享 UserDefaults（只迁一次，不覆盖已有值）
    static func migrateIfNeeded() {
        guard !migrated else { return }
        migrated = true
        guard let activeID = activeGroup?.id, let shared = UserDefaults(suiteName: activeID) else { return }
        let standard = UserDefaults.standard
        let oldSuite = activeID == legacyGroupID ? nil : UserDefaults(suiteName: legacyGroupID)
        let keys = [
            LicenseConfig.storeKey,
            LicenseConfig.deviceFallbackKey,
            LicenseConfig.cfgCustomURLKey,
            LicenseConfig.cfgLastGoodKey,
            LicenseConfig.reportKey,
            "dx_clock_offset_ms",
        ]
        for k in keys {
            if shared.object(forKey: k) == nil {
                if let v = standard.object(forKey: k) {
                    shared.set(v, forKey: k)
                } else if let v = oldSuite?.object(forKey: k) {
                    shared.set(v, forKey: k)
                }
            }
        }
        shared.synchronize()
    }

    static func stateURL(_ name: String) -> URL {
        migrateIfNeeded()
        let url = stateDirectory.appendingPathComponent(name)
        // 旧版状态在 Documents / 本沙盒回退目录 / 旧共享组：首次使用时复制到当前共享目录
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            var candidates: [URL] = []
            if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                candidates.append(docs.appendingPathComponent(name))
            }
            if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                candidates.append(base.appendingPathComponent("DaXiongShared/State").appendingPathComponent(name))
            }
            if let old = fm.containerURL(forSecurityApplicationGroupIdentifier: legacyGroupID),
               old.path != containerURL.path {
                candidates.append(old.appendingPathComponent("State").appendingPathComponent(name))
            }
            for old in candidates where fm.fileExists(atPath: old.path) {
                try? fm.copyItem(at: old, to: url)
                break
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

    // MARK: - 设备端诊断（写进系统日志，便于确认签名是否注入 App Group / 网络扩展权限）

    static var logChannelDescription: String {
        if let id = activeGroup?.id {
            return "AppGroup✓(\(id))"
        }
        return "AppGroup✗(回退本沙盒)"
    }

    /// 解析 embedded.mobileprovision 读取真实签名 entitlements
    static func signingDiagnostics() -> String {
        let bid = Bundle.main.bundleIdentifier ?? "?"
        guard let provURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: provURL),
              let text = String(data: data, encoding: .isoLatin1) else {
            return "签名: bundleID=\(bid) | embedded.mobileprovision 不可读（未签名包或已剥离）"
        }
        func arrayStrings(forKey key: String) -> [String] {
            guard let range = text.range(of: "<key>\(key)</key>") else { return [] }
            let tail = String(text[range.upperBound...])
            guard let a = tail.range(of: "<array>"), let b = tail.range(of: "</array>") else { return [] }
            return String(tail[a.upperBound..<b.lowerBound])
                .components(separatedBy: "<string>").dropFirst()
                .compactMap { $0.components(separatedBy: "</string>").first }
        }
        func stringValue(forKey key: String) -> String? {
            guard let range = text.range(of: "<key>\(key)</key>") else { return nil }
            let tail = String(text[range.upperBound...])
            guard tail.hasPrefix("<string>") else { return nil }
            return tail.dropFirst("<string>".count).components(separatedBy: "</string>").first
        }
        let groups = arrayStrings(forKey: "com.apple.security.application-groups")
        let ne = arrayStrings(forKey: "com.apple.developer.networking.networkextension")
        let team = stringValue(forKey: "com.apple.developer.team-identifier") ?? "?"
        return "签名: bundleID=\(bid) team=\(team) NE=[\(ne.joined(separator: ","))] AppGroup=[\(groups.joined(separator: ","))]"
    }

    /// 逐个 App Group 输出 nil / 可写 / 不可写 诊断
    static func groupProbeDiagnostics() -> String {
        let fm = FileManager.default
        return candidateGroupIDs.map { id in
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id) else {
                return "\(id):nil"
            }
            let probe = url.appendingPathComponent(".group-diag-\(getpid())")
            do {
                try Data("ok".utf8).write(to: probe, options: .atomic)
                try? fm.removeItem(at: probe)
                return "\(id):可写"
            } catch {
                return "\(id):不可写(\(error.localizedDescription))"
            }
        }.joined(separator: " | ")
    }
}

#if TUNNEL_EXTENSION
/// 扩展进程里没有驱动主队列的 RunLoop：核心调度/存储统一隔离到这个独立全局 Actor（协作线程池），
/// 不依赖主线程；由 TunnelRuntime 的独立 GCD 串行队列定时唤醒。
@globalActor
actor DXEngineActor {
    static let shared = DXEngineActor()
}
#endif

/// 隧道接管状态：VPN 隧道扩展连接期间，由扩展进程统一执行定时任务，主 App 不重复启动等待任务。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
enum DXTunnelMode {
    #if TUNNEL_EXTENSION
    /// 扩展进程自身就是执行者，永远不跳过调度
    static var isTakeover: Bool { false }
    static var isExtension: Bool { true }
    #else
    /// 主 App：由 DXVPNTunnelManager 在状态变化时更新（避免从调度器反向依赖 @MainActor 管理器）
    static var takeoverActive = false
    /// 主 App：VPN 开关开启且隧道处于已连接 / 连接中时视为扩展接管
    static var isTakeover: Bool { takeoverActive }
    static var isExtension: Bool { false }
    #endif
}

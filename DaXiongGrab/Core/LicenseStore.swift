import Foundation

/// 本地授权记录（对应安卓 AuthStore.Record）
struct AuthRecord: Codable, Equatable {
    var cardId: String = ""
    var minutes: Int = 0
    var deviceCode: String = ""
    var activatedAt: Int64 = 0
    var expireAt: Int64 = 0
    var issuedSec: Int64 = 0
    /// 是否来自「后台按设备直接授权」（无卡密）
    var deviceGrant: Bool = false
    /// 是否离线激活（连不上授权服务器时仅凭签名卡密激活），联网同步成功后清除
    var offline: Bool = false
    /// 已见过的最大可信时间，用于防时间回拨
    var lastSeen: Int64 = 0
    /// 是否被清单停用（封禁 / 卡密作废 / 卡密绑定其他设备）
    var blocked: Bool = false
    var blockedReason: String = ""
    /// 已确认该卡密被后台作废（清单 revoke=true）
    var cardRevoked: Bool = false
    /// 本机已应用过的授权清单 updatedAt（只接受更新的清单）
    var manifestAt: Int64 = 0
    /// 后台开启了全员限时免费
    var freeAccess: Bool = false
    /// 新用户免费试用记录（首次联网自动发放一次）
    var trial: Bool = false
}

/// 授权记录持久化（带 HMAC-SHA256 防篡改）。
/// 同一份记录写两处（UserDefaults + 应用私有目录隐藏文件 .dxa），读取时取签名有效且到期更晚的一份；
/// HMAC 密钥由本机设备码派生（DXAUTH1|设备码），篡改 / 删除单个存储都无法延长授权。
final class LicenseStore {
    static let shared = LicenseStore()

    private let lock = NSLock()
    private var cache: AuthRecord?
    private var cacheLoaded = false
    private let hmacPrefix = "DXAUTH1|"
    private let fileName = ".dxa"

    private init() {}

    private var macKey: String { hmacPrefix + LicenseDeviceInfo.code() }

    private var fileURL: URL? {
        let fm = FileManager.default
        // 放到 App Group 共享容器，VPN 隧道扩展进程也要校验授权；无共享容器时回退旧版 Application Support 路径
        if DXShared.isAppGroupAvailable {
            return DXShared.containerURL.appendingPathComponent(fileName)
        }
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let target = dir.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: target.path), DXShared.isAppGroupAvailable == false {
            // 无 App Group 时保持旧路径
        }
        return target
    }

    private func encode(_ r: AuthRecord) -> String? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(r) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func buildBlob(_ r: AuthRecord) -> String? {
        guard let dataStr = encode(r) else { return nil }
        let mac = LicenseCrypto.hmacSha256Hex(key: macKey, message: dataStr)
        let payload: [String: String] = ["d": dataStr, "m": mac]
        guard let blobData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        return String(data: blobData, encoding: .utf8)
    }

    private func parseBlob(_ blob: String?) -> AuthRecord? {
        guard let blob, !blob.isEmpty, let data = blob.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["d"] as? String, let m = obj["m"] as? String,
              !d.isEmpty, !m.isEmpty else { return nil }
        let expect = LicenseCrypto.hmacSha256Hex(key: macKey, message: d)
        guard LicenseCrypto.safeEquals(expect, m) else { return nil }
        guard let rd = d.data(using: .utf8), let r = try? JSONDecoder().decode(AuthRecord.self, from: rd) else { return nil }
        guard r.activatedAt > 0 else { return nil }
        // 免费记录没有到期时间（expireAt=0）也允许保留；其余记录必须带到期时间
        if r.expireAt <= 0 && !r.freeAccess { return nil }
        return r
    }

    private func migrateOldFileIfNeeded() {
        guard DXShared.isAppGroupAvailable,
              let url = fileURL,
              !FileManager.default.fileExists(atPath: url.path),
              let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let old = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.copyItem(at: old, to: url)
        }
    }

    private func readFile() -> AuthRecord? {
        migrateOldFileIfNeeded()
        guard let url = fileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 0, size.intValue < 64 * 1024,
              let blob = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parseBlob(blob)
    }

    func load() -> AuthRecord? {
        lock.lock()
        defer { lock.unlock() }
        if cacheLoaded { return cache }
        DXShared.migrateIfNeeded()
        let a = parseBlob(DXShared.defaults.string(forKey: LicenseConfig.storeKey))
        let b = readFile()
        let result: AuthRecord?
        if a == nil {
            result = b
        } else if b == nil {
            result = a
        } else {
            result = (a!.expireAt >= b!.expireAt) ? a : b
        }
        cache = result
        cacheLoaded = true
        return result
    }

    func save(_ record: AuthRecord) {
        lock.lock()
        defer { lock.unlock() }
        guard let blob = buildBlob(record) else { return }
        DXShared.defaults.set(blob, forKey: LicenseConfig.storeKey)
        cache = record
        cacheLoaded = true
        if let url = fileURL {
            if let data = blob.data(using: .utf8) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        cache = nil
        cacheLoaded = true
        DXShared.defaults.removeObject(forKey: LicenseConfig.storeKey)
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

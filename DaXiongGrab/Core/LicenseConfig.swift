import Foundation
import CryptoKit
import Security

/// iOS 版授权体系配置（与「抢购助手iOS授权后台 / projects/qianggou」授权工具配套）
/// 客户端只内置公钥，只能验签，不能签发卡密 / 清单；私钥与 GitHub Token 只保存在开发者本机后台。
enum LicenseConfig {
    /// 授权签名公钥（ECDSA P-256，X.509 SPKI DER 的 Base64）—— 对应 qianggou-auth 授权仓库
    static let publicKeyB64 = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE2reh0zfo/o9YxEE0nxRqgTb0LUqE5PbtqxKMS6CtAJT9CxI0hufUMtbXDuB4QL5lC641+rzxjO5KEwQ/iGOQKQ=="
    /// 卡密前缀（卡密格式：QG1.卡密ID.时长分钟.绑定设备码|0.签发时间秒.签名）
    static let cardPrefix = "QG1"
    /// 授权清单仓库
    static let repoOwner = "pdx6318"
    static let repoName = "qianggou-auth"
    static let repoBranch = "main"
    static let manifestFile = "auth.json"
    static let userAgent = "QiangGouAssistant-iOS/1.1.8"
    /// 响应头 Date 与本地时间偏差超过 12 小时视为不可信
    static let maxClockSkewMs: Int64 = 12 * 3600 * 1000
    static let maxCardMinutes = 60 * 24 * 366 * 10
    static let reportTopic = "rpt_qianggou_ee7013e2ea0f"
    static let reportHmacKey = "DXREP1|rpt_qianggou_ee7013e2ea0f|26a3cdf1bef7745de03b511602089567"

    // 本地存储键（与 App 其他状态分开）
    static let storeKey = "qianggou_auth_store_v1"
    static let cfgCustomURLKey = "qianggou_auth_custom_url"
    static let cfgLastGoodKey = "qianggou_auth_last_good"
    static let reportKey = "qianggou_auth_report"
    static let deviceFallbackKey = "qianggou_auth_device_fallback"

    private static func defaultURLs() -> [String] {
        let o = repoOwner, r = repoName, b = repoBranch, f = manifestFile
        let raw = "https://raw.githubusercontent.com/\(o)/\(r)/\(b)/\(f)"
        return [
            "https://gh-proxy.org/\(raw)",
            "https://hk.gh-proxy.com/\(raw)",
            "https://gh-proxy.com/\(raw)",
            "https://ghproxy.net/\(raw)",
            raw,
            "https://raw.gitmirror.com/\(o)/\(r)/\(b)/\(f)",
            "https://fastly.jsdelivr.net/gh/\(o)/\(r)@\(b)/\(f)",
            "https://gcore.jsdelivr.net/gh/\(o)/\(r)@\(b)/\(f)",
            "https://testingcf.jsdelivr.net/gh/\(o)/\(r)@\(b)/\(f)",
            "https://cdn.jsdelivr.net/gh/\(o)/\(r)@\(b)/\(f)"
        ]
    }

    /// 授权清单候选地址：自定义地址 > 上次成功地址 > 默认镜像
    static func manifestURLs() -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ s: String) {
            if !s.isEmpty && !seen.contains(s) { seen.insert(s); out.append(s) }
        }
        add(customURL)
        add(lastGood)
        for u in defaultURLs() { add(u) }
        return out
    }

    static var customURL: String {
        get { DXShared.defaults.string(forKey: cfgCustomURLKey) ?? "" }
        set { DXShared.defaults.set(resolveCustomURL(newValue), forKey: cfgCustomURLKey) }
    }

    static var lastGood: String {
        get { DXShared.defaults.string(forKey: cfgLastGoodKey) ?? "" }
        set { DXShared.defaults.set(newValue, forKey: cfgLastGoodKey) }
    }

    static func resolveCustomURL(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.lowercased().hasSuffix(".json") { s += "/" + manifestFile }
        return s
    }

    static func rememberGood(_ url: String) {
        if !url.isEmpty && lastGood != url { lastGood = url }
    }
}

/// 授权验签 / 摘要 / 编码工具（对齐 Android AuthCrypto：ECDSA P-256 + SHA-256，ASN.1 DER 签名）
enum LicenseCrypto {
    private static let base32Alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func isBase32Char(_ c: Character) -> Bool {
        base32Alphabet.contains(c)
    }

    static func base32(_ data: [UInt8], chars: Int) -> String {
        var out = ""
        var buffer = 0
        var bits = 0
        var idx = 0
        while out.count < chars && (idx < data.count || bits >= 5) {
            if bits < 5 {
                buffer = (buffer << 8) | Int(data[idx])
                idx += 1
                bits += 8
            }
            bits -= 5
            out.append(base32Alphabet[(buffer >> bits) & 0x1F])
        }
        return out
    }

    static func sha256Bytes(_ data: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: Data(data)))
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hmacSha256Hex(key: String, message: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return code.map { String(format: "%02x", $0) }.joined()
    }

    static func decodeB64Url(_ s: String) -> Data? {
        var cleaned = s.components(separatedBy: .whitespacesAndNewlines).joined()
        cleaned = cleaned.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while cleaned.count % 4 != 0 { cleaned.append("=") }
        return Data(base64Encoded: cleaned)
    }

    static func encodeB64Url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func safeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.count != y.count { return false }
        var diff = 0
        for i in 0..<x.count { diff |= Int(x[i] ^ y[i]) }
        return diff == 0
    }

    private static let publicKey: P256.Signing.PublicKey? = {
        guard let der = Data(base64Encoded: LicenseConfig.publicKeyB64), der.count >= 65 else { return nil }
        let raw = der.suffix(65)
        guard raw.first == 0x04 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: Data(raw))
    }()

    /// 验证 message 的 UTF-8 字节与 Base64URL(DER) 签名
    static func verify(message: String, signatureB64Url: String) -> Bool {
        guard let pub = publicKey, let sigData = decodeB64Url(signatureB64Url), sigData.count >= 8,
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: sigData) else { return false }
        return pub.isValidSignature(sig, for: Data(message.utf8))
    }
}

/// 本机设备码：Keychain 持久 UUID + Bundle ID 派生（卸载重装保持不变，8 位 Base32）
enum LicenseDeviceInfo {
    private static let lock = NSLock()
    private static var cached: String?
    private static let service = "com.qianggou.zhushou.ios.license"
    private static let account = "device_id"

    static func code() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached { return c }
        let sid = stableId()
        // 固定用主 App 的 Bundle ID：VPN 隧道扩展进程里 Bundle.main.bundleIdentifier 是扩展 ID，必须与主 App 算出同一设备码
        let bundle = DXShared.mainBundleID
        let hash = LicenseCrypto.sha256Bytes(Array("DXDEV1|\(sid)|\(bundle)".utf8))
        let c = LicenseCrypto.base32(hash, chars: 8)
        cached = c
        return c
    }

    private static func stableId() -> String {
        if let k = keychainRead(), !k.isEmpty { return k }
        DXShared.migrateIfNeeded()
        let ud = DXShared.defaults
        if let fallback = ud.string(forKey: LicenseConfig.deviceFallbackKey), !fallback.isEmpty {
            keychainWrite(fallback)
            return fallback
        }
        let id = UUID().uuidString
        keychainWrite(id)
        ud.set(id, forKey: LicenseConfig.deviceFallbackKey)
        return id
    }

    private static func keychainRead() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func keychainWrite(_ value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// 授权服务器时钟：用 HTTP 响应头 Date 与本地时间中点算偏移，进程内用单调时钟推进防回拨
enum LicenseServerClock {
    private static let lock = NSLock()
    private static var offsetMs: Int64 = 0
    private static var anchorElapsed: Int64 = 0
    private static var anchorServerMs: Int64 = 0

    static func wallMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    static func uptimeMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    static func sync(offset: Int64) {
        let o = abs(offset) <= LicenseConfig.maxClockSkewMs ? offset : 0
        lock.lock()
        offsetMs = o
        anchorElapsed = uptimeMs()
        anchorServerMs = wallMs() + o
        lock.unlock()
    }

    static func now() -> Int64 {
        lock.lock()
        let off = offsetMs
        let elapsed = anchorElapsed
        let anchorServer = anchorServerMs
        lock.unlock()
        let wall = wallMs() + off
        let mono: Int64 = anchorServer > 0 ? anchorServer + (uptimeMs() - elapsed) : 0
        return max(wall, mono)
    }
}

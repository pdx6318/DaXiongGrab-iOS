import Foundation

/// 授权相关错误（面向用户的文案；offlineOk 表示允许降级为离线激活 / 离线判定）
struct LicenseError: Error, Equatable {
    let message: String
    let offlineOk: Bool

    init(_ message: String, offlineOk: Bool = false) {
        self.message = message
        self.offlineOk = offlineOk
    }
}

/// 卡密：`<卡密前缀>.<卡密ID>.<时长分钟>.<绑定设备码|0>.<签发时间秒>.<签名>`
/// 签名：对前 5 段字符串做 ECDSA P-256 / SHA-256 的 ASN.1 DER 签名，Base64URL 无填充。
struct AuthCard {
    let raw: String
    let cardId: String
    let minutes: Int
    /// 空串表示未绑定设备
    let deviceCode: String
    let issuedSec: Int64

    static func parse(_ input: String?) throws -> AuthCard {
        guard let input else { throw LicenseError("请输入卡密") }
        var cleaned = input.replacingOccurrences(of: "[\\s\\u3000]+", with: "", options: .regularExpression)
        if cleaned.isEmpty { throw LicenseError("请输入卡密") }
        let chars = Array(cleaned)
        let prefix = LicenseConfig.cardPrefix
        guard chars.count >= 4, String(chars[0..<3]).uppercased() == prefix.uppercased(), chars[3] == "." else {
            throw LicenseError("卡密格式不正确（应以 \(prefix). 开头）")
        }
        cleaned = prefix + String(chars[3...])
        let parts = cleaned.components(separatedBy: ".")
        guard parts.count == 6 else {
            throw LicenseError("卡密格式不正确，请确认复制完整")
        }
        let id = parts[1].uppercased()
        let minutesStr = parts[2]
        let deviceRaw = parts[3].uppercased()
        let issuedStr = parts[4]
        let sig = parts[5]

        guard id.count == 6 else { throw LicenseError("卡密格式不正确（ID 长度错误）") }
        for ch in id where !LicenseCrypto.isBase32Char(ch) {
            throw LicenseError("卡密格式不正确（ID 含非法字符）")
        }
        guard let minutes = Int(minutesStr) else {
            throw LicenseError("卡密格式不正确（时长错误）")
        }
        guard minutes > 0 && minutes <= LicenseConfig.maxCardMinutes else {
            throw LicenseError("卡密格式不正确（时长超出范围）")
        }
        var device = ""
        if deviceRaw != "0" {
            guard deviceRaw.count == 8 else {
                throw LicenseError("卡密格式不正确（设备码错误）")
            }
            for ch in deviceRaw where !LicenseCrypto.isBase32Char(ch) {
                throw LicenseError("卡密格式不正确（设备码含非法字符）")
            }
            device = deviceRaw
        }
        guard let issued = Int64(issuedStr), issued > 0 else {
            throw LicenseError("卡密格式不正确（签发时间错误）")
        }
        guard !sig.isEmpty else {
            throw LicenseError("卡密格式不正确（缺少签名）")
        }
        let message = "\(prefix).\(id).\(minutes).\(device.isEmpty ? "0" : device).\(issued)"
        guard LicenseCrypto.verify(message: message, signatureB64Url: sig) else {
            throw LicenseError("卡密无效（校验未通过，请确认卡密完整且未被改动）")
        }
        return AuthCard(raw: message + "." + sig, cardId: id, minutes: minutes, deviceCode: device, issuedSec: issued)
    }
}

// MARK: - 清单 JSON 取值工具

func licenseString(_ v: Any?) -> String {
    if let s = v as? String { return s }
    return ""
}

func licenseInt64(_ v: Any?) -> Int64 {
    if let n = v as? NSNumber { return n.int64Value }
    if let s = v as? String { return Int64(s) ?? 0 }
    return 0
}

func licenseInt(_ v: Any?) -> Int {
    Int(licenseInt64(v))
}

func licenseBool(_ v: Any?) -> Bool {
    if let n = v as? NSNumber { return n.boolValue }
    if let b = v as? Bool { return b }
    return false
}

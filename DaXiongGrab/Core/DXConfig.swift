import Foundation

/// 站点协议常量与业务配置，逐项对齐安卓 v2.16.0（原 大熊.js 请求口径）。
enum DXConfig {
    static let baseURL = "https://yiyihaowu.cn"
    static let origin = "https://yiyihaowu.cn"
    static let referer = "https://yiyihaowu.cn/uh5/index.html"
    static let loginURL = "https://yiyihaowu.cn/uh5/index.html"
    static let h5BaseURL = "https://yiyihaowu.cn/uh5/index.html"
    static let h5MineURL = h5BaseURL + "#/mine"
    static let h5TaskURL = h5BaseURL + "#/task"

    /// 与原脚本一致的指纹，保持请求头不变
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 15_3_1 like Mac OS X) AppleWebKit/605.1.15"
    static let acceptLanguage = "zh-CN,zh-Hans;q=0.9"
    static let acceptJSON = "application/json, text/plain, */*"
    static let cookieName = "PHPSESSID"

    static let concurrency = 5
    static let durationSec = 8
    /// 开抢前 3 秒启动请求
    static let earlyMs: Int64 = 3000
    /// 提前 5 分钟重新校准服务器时钟
    static let preWakeMs: Int64 = 5 * 60_000
    /// 预热窗口内（开抢前 8 秒）复验 Cookie
    static let recheckLeadMs: Int64 = 8000
    /// 定时等待期每 15 分钟复验一次 Cookie
    static let recheckIntervalMs: Int64 = 15 * 60_000
    /// 迟到保护宽限 1 秒
    static let lateGraceMs: Int64 = 1000
    static let connectTimeout: TimeInterval = 3.0
    static let readTimeout: TimeInterval = 3.0
    /// 抢购请求读超时：服务器在开抢瞬间会先压住请求再放行，3 秒会在开抢点把请求掐断，需放宽到 6 秒
    static let grabTimeout: TimeInterval = 6.0
    static let defaultProductID = "7628270"

    /// 关键词提醒：每半小时（整点 / 半点）在「即将开始」列表里扫描一次
    static let alertIntervalMs: Int64 = 30 * 60_000
    static let pushplusSendURL = "https://www.pushplus.plus/send"

    static let stopKeywords = [
        "活动暂未上线，敬请期待!",
        "您暂时无法领取该任务",
        "同一IP30内只能在同一店铺下单一次",
        "今日单量已到上限",
        "您近30天"
    ]

    static let orderListBody = "{\"status\":1,\"page_num\":20,\"order_type\":1,\"shop_type\":\"0\","
        + "\"task_start\":\"\",\"order_sn\":\"\",\"page\":1,\"task_end\":\"\"}"

    static func grabURL(_ productID: String) -> URL? {
        let encoded = productID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? productID
        return URL(string: baseURL + "/t/receive?t_id=" + encoded)
    }

    static func orderListURL() -> URL? { URL(string: baseURL + "/o/orderlist") }

    // MARK: - Cookie

    /// 从整段 Cookie / PHPSESSID=xxx / 纯会话值中提取 PHPSESSID 的值
    static func extractSessionValue(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let pattern = "(?:^|[;\\s])PHPSESSID=([^;\\s,]+)"
        if let match = firstCapture(pattern, in: raw) {
            return sanitizeSession(match)
        }
        return sanitizeSession(raw)
    }

    static func formatCookie(_ session: String) -> String {
        session.isEmpty ? "" : "\(cookieName)=\(session)"
    }

    private static func sanitizeSession(_ value: String) -> String? {
        var v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.count >= 2,
           (v.hasPrefix("\"") && v.hasSuffix("\"") || v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard v.count >= 8, v.count <= 128 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~%+-=/")
        guard v.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return v
    }

    static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    /// 判断显示名是否为手机号 / 纯数字账号，界面不展示手机号
    static func isPhoneLike(_ value: String) -> Bool {
        let compact = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard !compact.isEmpty else { return false }
        let phone = "^(\\+?86)?1[3-9]\\d{9}$"
        let masked = "^(\\+?86)?1[3-9]\\d[*xX]{4}\\d{4}$"
        let digits = "^\\d{5,}$"
        for p in [phone, masked, digits] {
            if compact.range(of: p, options: .regularExpression) != nil { return true }
        }
        return false
    }

    // MARK: - 时间格式（站点北京时间 UTC+8）

    static var beijingZone: TimeZone { TimeZone(secondsFromGMT: 8 * 3600)! }

    static func formatStamp(_ serverMs: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijingZone
        return f.string(from: Date(timeIntervalSince1970: Double(serverMs) / 1000.0))
    }

    static func formatClock(_ serverMs: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijingZone
        return f.string(from: Date(timeIntervalSince1970: Double(serverMs) / 1000.0))
    }

    static func formatDateTime(_ serverMs: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijingZone
        return f.string(from: Date(timeIntervalSince1970: Double(serverMs) / 1000.0))
    }

    static func formatProductStart(_ serverMs: Int64) -> String {
        let day = DateFormatter()
        day.dateFormat = "MM-dd HH:mm"
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = beijingZone
        let date = Date(timeIntervalSince1970: Double(serverMs) / 1000.0)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let target = calendar.startOfDay(for: date)
        let diff = calendar.dateComponents([.day], from: today, to: target).day ?? 0
        let prefix: String
        switch diff {
        case 0: prefix = "今天 "
        case 1: prefix = "明天 "
        case 2: prefix = "后天 "
        default: prefix = ""
        }
        return prefix + day.string(from: date)
    }

    static func countdown(_ remainingMs: Int64) -> String {
        let total = max(0, remainingMs) / 1000
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    /// 解析站点 task_start（北京时间 yyyy-MM-dd HH:mm[:ss]）为真实 epoch 毫秒
    static func parseServerTime(_ raw: String) -> Int64? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count == 16 { s += ":00" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijingZone
        guard let date = f.date(from: s) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000.0)
    }

    /// 解析 HTTP 响应头 Date（RFC1123）
    static func parseHTTPDate(_ raw: String?) -> Int64? {
        guard let raw = raw else { return nil }
        let f = DateFormatter()
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        guard let date = f.date(from: raw) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000.0)
    }
}

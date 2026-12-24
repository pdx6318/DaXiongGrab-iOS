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
    /// 开抢前 2 秒启动请求
    static let earlyMs: Int64 = 2000
    /// 提前启动的秒数（仅用于文案展示）
    static var earlySec: Int64 { earlyMs / 1000 }
    /// 提前 5 分钟重新校准服务器时钟
    static let preWakeMs: Int64 = 5 * 60_000
    /// 预热窗口内（开抢前 8 秒）复验 Cookie
    static let recheckLeadMs: Int64 = 8000
    /// 定时等待期每 15 分钟复验一次 Cookie
    static let recheckIntervalMs: Int64 = 15 * 60_000
    /// 迟到保护宽限 1 秒（进程仍在但读取误差）
    static let lateGraceMs: Int64 = 1000
    /// 应用被上划关闭后重新打开 / 点击提醒通知时的补抢窗口：开抢后 30 秒内仍立即发起抢购
    static let catchUpWindowMs: Int64 = 30_000
    static let connectTimeout: TimeInterval = 3.0
    static let readTimeout: TimeInterval = 3.0
    /// 抢购请求读超时：服务器在开抢瞬间会先压住请求再放行，3 秒会在开抢点把请求掐断，需放宽到 6 秒
    static let grabTimeout: TimeInterval = 6.0
    static let defaultProductID = "7628270"

    /// 关键词提醒：每半小时（整点 / 半点）在「即将开始」列表里扫描一次
    static let alertIntervalMs: Int64 = 30 * 60_000
    static let pushplusSendURL = "https://www.pushplus.plus/send"

    /// 站点提示任务已抢光：结束本次任务并按「未抢到」提示原因
    static let soldOutKeywords = [
        "任务抢光了，下次再来吧",
        "抢光了，下次再来吧",
        "任务抢光了"
    ]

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
        day.dateFormat = "MM-dd HH:mm:ss"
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

    /// 站点时间字符串是否精确到秒（yyyy-MM-dd HH:mm:ss）
    static func hasSecondPrecision(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).count >= 19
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

    // MARK: - 近30天抢购上限

    /// 恢复可抢日期的展示文案（北京时间 yyyy-MM-dd）
    static func formatLimitDate(_ serverMs: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijingZone
        return f.string(from: Date(timeIntervalSince1970: Double(serverMs) / 1000.0))
    }

    /// 解析站点返回的「您近30天已达抢购上限，请在2027-01-05号以后再抢购」提示；
    /// 没有此类提示返回 nil。解析不到具体日期时按当前时间 + 30 天兜底。
    static func parseGrabLimit(usermsg: String?, body: String, now: Int64) -> DXGrabLimit? {
        let decodedBody = DXAPI.unescape(body)
        let candidates: [String] = [usermsg ?? "", decodedBody]
        var hit = ""
        for raw in candidates where !raw.isEmpty {
            if raw.contains("近30天")
                || (raw.contains("30天") && (raw.contains("上限") || raw.contains("抢购")))
                || raw.contains("以后再抢购") {
                hit = raw
                break
            }
        }
        guard !hit.isEmpty else { return nil }

        var message = ""
        if let u = usermsg?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty,
           u.contains("30天") || u.contains("上限") || u.contains("再") {
            message = u
        } else {
            for pattern in ["\"usermsg\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"",
                            "\"msg\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\""] {
                if let m = firstCapture(pattern, in: decodedBody), !m.isEmpty {
                    message = DXAPI.unescape(m)
                    break
                }
            }
            if message.isEmpty {
                let trimmed = decodedBody.trimmingCharacters(in: .whitespacesAndNewlines)
                message = trimmed.hasPrefix("{") ? "您近30天已达抢购上限" : String(trimmed.prefix(120))
            }
        }

        let dateText = usermsg ?? decodedBody
        var untilMs: Int64 = 0
        let patterns = ["(\\d{4})\\s*[-/.年]\\s*(\\d{1,2})\\s*[-/.月]\\s*(\\d{1,2})"]
        let ns = dateText as NSString
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            if let m = regex.firstMatch(in: dateText, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges >= 4,
               let y = Int(ns.substring(with: m.range(at: 1))),
               let mo = Int(ns.substring(with: m.range(at: 2))),
               let d = Int(ns.substring(with: m.range(at: 3))),
               (2000...2100).contains(y), (1...12).contains(mo), (1...31).contains(d) {
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = beijingZone
                var comps = DateComponents()
                comps.year = y; comps.month = mo; comps.day = d
                comps.hour = 0; comps.minute = 0; comps.second = 0
                if let date = cal.date(from: comps) {
                    untilMs = Int64(date.timeIntervalSince1970 * 1000)
                    break
                }
            }
        }
        if untilMs <= now { untilMs = now + 30 * 86_400_000 }
        return DXGrabLimit(message: message, untilMs: untilMs, detectedAt: now)
    }
}

/// 应用版本号（读取打包后的 Info.plist，构建时由 CI 自动递增）
enum DXAppInfo {
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "-"
    }
    static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "-"
    }
    static var text: String { "v\(version)（build \(build)）" }
}

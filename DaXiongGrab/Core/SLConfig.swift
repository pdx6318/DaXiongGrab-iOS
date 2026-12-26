import Foundation

/// 石榴抢购（16惠选 6.16huixuan.com）协议常量、请求体构造、时间与提示解析。
/// 逐项对齐安卓「石榴助手」v1.8.1（TrialConfig / ApiClient / MidnightScheduler / ApplyManager）。
enum SLConfig {
    static let baseURL = "https://6.16huixuan.com"
    static let origin = "https://16huixuan.com"
    static let referer = "https://16huixuan.com/ioscollectionedition//"
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 15_3_1 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Mobile/15E148 MicroMessenger/8.0.43(0x18002b2d) NetType/4G Language/zh_CN"
    static let accept = "application/json, text/plain, */*"
    static let acceptLanguage = "zh-CN,zh-Hans;q=0.9"
    static let contentType = "application/json;charset=utf-8"
    static let cookieName = "PHPSESSID"

    static let pathTrialList = "/api/Activity/activityTrial"
    static let pathApply = "/api/RobOrder/robOrderTrial"
    static let pathLogin = "/api/Login/login"
    static let pathUserInfo = "/api/UserInfo/userInfo"
    static let pathOrderIndex = "/api/Order/index"
    static let pathLowPrice = "/api/Activity/lowPrice"
    static let pathWxIndex = "/api/Index/wxIndex"
    static let pathActivityView = "/api/Activity/activityView"
    static let pathRobOrder = "/api/RobOrder/robOrder"
    static let pathH5UserInfo = "/api/UserInfo/index"
    static let pathOrderView = "/api/Order/orderView"

    static let h5BaseURL = "https://6.16huixuan.com/"
    static let h5OrderURL = "https://6.16huixuan.com/dist/#/order?type=1"
    static let h5MineURL = "https://6.16huixuan.com/dist/#/personal"
    static let h5BuyingPrefix = "https://6.16huixuan.com/dist/#/buying?id="

    static let defaultOrderTimeOutSec = 1200
    static let defaultGrabOffsetSec = 17
    static let trialPageSize = 10
    static let zeroPageSize = 100
    static let seckillPageSize = 50

    // MARK: - 调度常量（对齐 GrabScheduler / GrabManager / JobRunner / OrderCheckScheduler）
    static let preWakeMs: Int64 = 13000
    static let lateGraceMs: Int64 = 3000
    static let prewarmLeadMs: Int64 = 9000
    static let prewarmMinLeadMs: Int64 = 8600
    static let maxPrewarmCooldownWaitMs: Int64 = 6000
    static let maxCooldownRetry = 1
    static let defaultCooldownSec = 8
    static let maxCooldownWaitSec = 20
    static let cooldownBufferMs: Int64 = 600
    static let grabTimeout: TimeInterval = 30.0

    static let orderCheckStartHour = 8
    static let orderCheckEndHour = 21
    static let orderCheckMinute = 25

    // MARK: - 图片地址

    static func imageURL(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return URL(string: s) }
        if s.hasPrefix("//") { return URL(string: "https:" + s) }
        return URL(string: baseURL + (s.hasPrefix("/") ? "" : "/") + s)
    }

    // MARK: - JSON 请求体

    static func jsonEscape(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            switch ch.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            default:
                if ch.value < 0x20 {
                    out += String(format: "\\u%04x", ch.value)
                } else {
                    out.unicodeScalars.append(ch)
                }
            }
        }
        return out
    }

    static func buildLoginBody(phone: String, password: String) -> String {
        "{\"phone\":\"\(jsonEscape(phone))\",\"password\":\"\(jsonEscape(password))\"}"
    }

    static func buildApplyBody(accountId: Int64, activityId: Int64) -> String {
        "{\"id\":\(accountId),\"activityId\":\(activityId),\"ticketId\":\"\",\"competeTrialImg\":[\"1\",\"1\"],"
            + "\"recommendBabyImg\":\"1\",\"enshrineBabyImg\":\"1\",\"shoppingCartImg\":\"1\",\"enshrineShopImg\":\"\","
            + "\"support_one\":\"1\",\"support_two\":\"1\",\"support_thr\":\"1\"}"
    }

    static func buildTrialListBody(userId: Int64, pageIndex: Int, pageSize: Int, idExclude: String = "0") -> String {
        "{\"categoryId\":[],\"onlineTime\":\"\",\"onTrial\":0,\"price\":\"\",\"platform\":[],\"state\":[],"
            + "\"orderType\":[],\"enterType\":[],\"minPrice\":\"\",\"maxPrice\":\"\",\"id\":\(userId),"
            + "\"pageIndex\":\(pageIndex),\"pageSize\":\(pageSize),\"id_exclude\":\"\(jsonEscape(idExclude))\"}"
    }

    static func buildOrderIndexBody(userId: Int64, type: Int, pageIndex: Int, pageSize: Int) -> String {
        "{\"id\":\(userId),\"type\":\(type),\"pageIndex\":\(pageIndex),\"pageSize\":\(pageSize),\"shopName\":\"\",\"orderNum\":\"\"}"
    }

    static func buildLowPriceBody(userId: Int64, pageIndex: Int, pageSize: Int, states: [Int]? = nil) -> String {
        let stateJSON: String
        if let states = states, !states.isEmpty {
            stateJSON = "[" + states.map { String($0) }.joined(separator: ",") + "]"
        } else {
            stateJSON = "\"\""
        }
        return "{\"categoryId\":[],\"onlineTime\":\"\",\"onTrial\":0,\"price\":\"\",\"platform\":\"\",\"state\":\(stateJSON),"
            + "\"orderType\":[],\"enterType\":[],\"minPrice\":\"\",\"maxPrice\":\"\",\"id\":\(userId),"
            + "\"pageIndex\":\(pageIndex),\"pageSize\":\(pageSize),\"id_exclude\":\"\",\"keyword\":\"\"}"
    }

    /// 首页聚合列表（/api/Index/wxIndex）：activityType 1=抢购秒杀 2=0元 4=试用；state 0=全部
    static func buildWxIndexBody(state: Int, activityType: Int, pageIndex: Int, pageSize: Int) -> String {
        "{\"state\":\(state),\"activityType\":\(activityType),\"pageIndex\":\(pageIndex),\"pageSize\":\(pageSize)}"
    }

    static func buildActivityViewBody(userId: Int64, activityId: Int64) -> String {
        "{\"id\":\(userId),\"activityId\":\(activityId)}"
    }

    static func buildRobOrderBody(userId: Int64, activityId: Int64) -> String {
        "{\"id\":\(userId),\"activityId\":\(activityId)}"
    }

    static func buildOrderViewBody(userId: Int64, orderId: Int64) -> String {
        "{\"id\":\(userId),\"orderId\":\(orderId)}"
    }

    static func buildH5UserBody(userId: Int64) -> String {
        "{\"id\":\(userId)}"
    }

    // MARK: - Cookie 归一化

    static func normalizeSession(_ raw: String?) -> String {
        guard let raw = raw else { return "" }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        let compact = text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        for part in compact.split(separator: ";") {
            var p = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
            if p.lowercased().hasPrefix("cookie:") {
                p = String(p.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let eq = p.firstIndex(of: "=") {
                let key = p[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
                if key.lowercased() == cookieName.lowercased() {
                    var value = p[p.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
                        value = String(value.dropFirst().dropLast())
                    }
                    return value
                }
            }
        }
        var value = text.replacingOccurrences(of: "[\\s;\"']", with: "", options: .regularExpression)
        if value.lowercased().hasPrefix(cookieName.lowercased() + "=") {
            value = String(value.dropFirst(cookieName.count + 1))
        }
        return value
    }

    static func validateSession(_ raw: String) -> String? {
        let v = normalizeSession(raw)
        guard v.count >= 8, v.count <= 128 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~%+-=/,")
        guard v.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return v
    }

    // MARK: - 时间工具（服务器时钟域，北京时间 UTC+8）

    static func countdown(_ remainingMs: Int64) -> String { DXConfig.countdown(remainingMs) }
    static func dateTime(_ ms: Int64) -> String { DXConfig.formatProductStart(ms) }
    static func fullDateTime(_ ms: Int64) -> String { DXConfig.formatDateTime(ms) }
    static func clock(_ ms: Int64) -> String { DXConfig.formatClock(ms) }

    static func beijingHourMinute(_ ms: Int64) -> (hour: Int, minute: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DXConfig.beijingZone
        let comps = cal.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: Double(ms) / 1000))
        return (comps.hour ?? 0, comps.minute ?? 0)
    }

    /// 下一个 hour:minute:second（北京时间；今天已过则取明天），返回 epoch 毫秒
    static func nextHourApplyAt(nowMs: Int64, hour: Int, minute: Int, second: Int = 0) -> Int64 {
        let h = max(0, min(23, hour))
        let m = max(0, min(59, minute))
        let s = max(0, min(59, second))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DXConfig.beijingZone
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = h
        comps.minute = m
        comps.second = s
        guard var target = cal.date(from: comps) else { return nowMs + 60_000 }
        if target.timeIntervalSince1970 * 1000 <= Double(nowMs) {
            target = cal.date(byAdding: .day, value: 1, to: target) ?? target.addingTimeInterval(86_400)
        }
        return Int64((target.timeIntervalSince1970 * 1000).rounded())
    }

    /// 下一个 00:01
    static func nextMidnightApplyAt(nowMs: Int64) -> Int64 {
        nextHourApplyAt(nowMs: nowMs, hour: 0, minute: 1)
    }

    /// 下一个 8:25 ~ 21:25 的整点 25 分（epoch 毫秒）
    static func nextOrderCheckAt(nowMs: Int64) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DXConfig.beijingZone
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        let today = cal.startOfDay(for: now)
        for day in 0...1 {
            guard let d = cal.date(byAdding: .day, value: day, to: today) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: d)
            for h in orderCheckStartHour...orderCheckEndHour {
                comps.hour = h
                comps.minute = orderCheckMinute
                comps.second = 0
                if let t = cal.date(from: comps) {
                    let ms = Int64((t.timeIntervalSince1970 * 1000).rounded())
                    if Double(ms) > Double(nowMs) + 200 { return ms }
                }
            }
        }
        return nowMs + 3_600_000
    }

    // MARK: - 提示文案解析

    static func trialTimeText(hour: Int, minute: Int, second: Int = 0) -> String {
        String(format: "%02d:%02d:%02d", max(0, min(23, hour)), max(0, min(59, minute)), max(0, min(59, second)))
    }

    /// 根据接口提示计算重试时间：默认下一个 00:01:00；「请X点再来」取下一个 X:01:00。
    /// 用户在「试用定时申请」栏设置了固定时间点时，直接取下一个自定义 HH:mm:ss。
    static func resolveRetryAt(msg: String, now: Int64,
                               customHour: Int? = nil, customMinute: Int? = nil, customSecond: Int? = nil) -> Int64 {
        if let h = customHour, let m = customMinute {
            return nextHourApplyAt(nowMs: now, hour: h, minute: m, second: customSecond ?? 0)
        }
        var hour = parseRetryHour(msg)
        if hour < 0 { hour = 0 }
        return nextHourApplyAt(nowMs: now, hour: hour, minute: 1)
    }

    /// 试用定时申请目标时间：用户在「定时申请时间」里设置了自定义时间时严格使用该 HH:mm:ss；
    /// 未设置时与普通试用申请一致，按接口提示取下一个整点（默认 00:01）。
    static func nextTrialApplyAt(nowMs: Int64, custom: Bool, hour: Int, minute: Int, second: Int,
                                 msg: String = "请0点再来") -> Int64 {
        resolveRetryAt(msg: msg, now: nowMs,
                       customHour: custom ? hour : nil,
                       customMinute: custom ? minute : nil,
                       customSecond: custom ? second : nil)
    }

    /// 界面展示用：当前生效的试用定时申请时间文案
    static func trialApplyTimeLabel(custom: Bool, hour: Int, minute: Int, second: Int) -> String {
        custom ? trialTimeText(hour: hour, minute: minute, second: second) : "默认 00:01"
    }

    /// 解析「请X点再来 / 请10:00再来 / 请十点后再来」里的小时（0-23），解析不到返回 -1
    static func parseRetryHour(_ msg: String) -> Int {
        let t = msg.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .replacingOccurrences(of: "：", with: ":")
        let ns = t as NSString
        if let regex = try? NSRegularExpression(pattern: "(\\d{1,2}):00") {
            for m in regex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                if let h = safeHour(ns.substring(with: m.range(at: 1))) { return h }
            }
        }
        if let regex = try? NSRegularExpression(pattern: "(\\d{1,2}|[零〇一二两三四五六七八九十]{1,3})点") {
            for m in regex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                let h = parseHourWord(ns.substring(with: m.range(at: 1)))
                if h >= 0 { return h }
            }
        }
        return -1
    }

    /// 解析站点字段里的整点小时（transform_time = "10" / "10:00" / "10点" / "十点"）
    static func parseHourToken(_ token: String) -> Int {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.lowercased() == "null" { return -1 }
        let ns = t as NSString
        if let regex = try? NSRegularExpression(pattern: "(\\d{1,2})") {
            if let m = regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               let h = safeHour(ns.substring(with: m.range(at: 1))) {
                return h
            }
        }
        if let regex = try? NSRegularExpression(pattern: "([零〇一二两三四五六七八九十]{1,3})") {
            if let m = regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
                return parseHourWord(ns.substring(with: m.range(at: 1)))
            }
        }
        return -1
    }

    private static func safeHour(_ s: String) -> Int? {
        guard let h = Int(s), h >= 0, h <= 23 else { return nil }
        return h
    }

    private static func cnDigit(_ c: Character) -> Int {
        switch c {
        case "零", "〇": return 0
        case "一": return 1
        case "二", "两": return 2
        case "三": return 3
        case "四": return 4
        case "五": return 5
        case "六": return 6
        case "七": return 7
        case "八": return 8
        case "九": return 9
        default: return -1
        }
    }

    private static func parseHourWord(_ s: String) -> Int {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.range(of: "^\\d{1,2}$", options: .regularExpression) != nil {
            if let h = Int(t), h >= 0, h <= 23 { return h }
            return -1
        }
        guard t.range(of: "^[零〇一二两三四五六七八九十]{1,3}$", options: .regularExpression) != nil else { return -1 }
        let chars = Array(t)
        if let tenIdx = chars.firstIndex(of: "十") {
            let left = String(chars[..<tenIdx])
            let right = String(chars[(tenIdx + 1)...])
            let tens = left.isEmpty ? 1 : cnDigit(left.first!)
            let units = right.isEmpty ? 0 : cnDigit(right.first!)
            if tens < 0 || units < 0 || tens > 2 { return -1 }
            let h = tens * 10 + units
            return (h >= 0 && h <= 23) ? h : -1
        }
        guard chars.count == 1 else { return -1 }
        let h = cnDigit(chars[0])
        return (h >= 0 && h <= 23) ? h : -1
    }

    /// 命中「需定时再来」类提示（0点/零点/人数已满/请X点再来等）
    static func isMidnightMessage(_ msg: String) -> Bool {
        let t = msg.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .replacingOccurrences(of: "：", with: ":")
        let keys = ["0点", "零点", "0:00", "00:00", "人数已满", "已约满", "约满", "午夜", "12点后再",
                    "下个时段", "尚未开始", "未开始", "尚未开抢", "未开抢", "明天再来", "明日再来",
                    "明天再试", "明日再试"]
        for k in keys where t.contains(k) { return true }
        return (t.contains("再来") || t.contains("再试") || t.contains("再来申请")) && parseRetryHour(t) >= 0
    }

    /// 命中登录失效类提示（code == -200 或 msg 含需要重新登录）
    static func isAuthMessage(code: Int, msg: String) -> Bool {
        if code == -200 { return true }
        let keys = ["重新登录", "请先登录", "用户异常", "登录失效", "未登录", "请登录"]
        for k in keys where msg.contains(k) { return true }
        return false
    }

    /// 命中冷却类提示
    static func isCooldownMessage(_ msg: String) -> Bool {
        let t = msg.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        let keys = ["秒后再", "分钟后再", "分后再", "频繁", "冷却", "稍后再", "下个时段", "一会再"]
        for k in keys where t.contains(k) { return true }
        return false
    }

    /// 从冷却提示里解析需要等待的秒数（「操作频繁,请8秒后再试」→ 8；「请2分钟后再试」→ 120），解析不到返回 0
    static func parseCooldownSeconds(_ msg: String) -> Int {
        let t = msg.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        let ns = t as NSString
        if let regex = try? NSRegularExpression(pattern: "(\\d+)\\s*分(?:钟)?(?:后再|后)") {
            if let m = regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               let v = Int(ns.substring(with: m.range(at: 1))), v > 0 {
                return min(600, v * 60)
            }
        }
        if let regex = try? NSRegularExpression(pattern: "(\\d+)\\s*秒(?:后再|后)") {
            if let m = regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               let v = Int(ns.substring(with: m.range(at: 1))), v > 0 {
                return min(600, v)
            }
        }
        return 0
    }

    /// 0元抢购目标时刻（服务器时钟域）：serverDateMs + count_down 秒 + 偏移秒
    static func computeTarget(detail: SLActivityDetail, offsetSec: Int, fallbackNow: Int64) -> Int64 {
        let base = detail.serverDateMs > 0 ? detail.serverDateMs : fallbackNow
        let off = max(-5, min(60, offsetSec))
        return base + max(0, detail.countDown) * 1000 + Int64(off) * 1000
    }

    /// 下一波放库存的整点时刻（服务器时钟域，不含偏移）
    static func releaseBoundary(detail: SLActivityDetail, fallbackNow: Int64) -> Int64 {
        let base = detail.serverDateMs > 0 ? detail.serverDateMs : fallbackNow
        return base + max(0, detail.countDown) * 1000
    }
}

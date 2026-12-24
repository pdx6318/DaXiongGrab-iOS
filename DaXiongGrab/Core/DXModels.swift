import Foundation

enum AccountState: String, Codable, Equatable {
    case idle
    case scheduled
    case waiting
    case running
    case success
    case orderUnknown
    case sessionInvalid
    case stopKeyword
    case timeout
    case stopped
    case failed
    /// 站点提示近30天抢购已达上限，账号在恢复日期前不参与抢购活动
    case limited

    var isActive: Bool {
        switch self {
        case .scheduled, .waiting, .running: return true
        default: return false
        }
    }

    var text: String {
        switch self {
        case .idle: return "空闲"
        case .scheduled, .waiting: return "定时中"
        case .running: return "抢购中…"
        case .success: return "抢购成功！"
        case .orderUnknown: return "待确认"
        case .sessionInvalid: return "Cookie 过期"
        case .stopKeyword: return "已停止"
        case .timeout: return "未抢到"
        case .stopped: return "已停止"
        case .failed: return "异常"
        case .limited: return "抢购受限"
        }
    }

    var colorName: String {
        switch self {
        case .scheduled, .waiting: return "info"
        case .running: return "running"
        case .success: return "success"
        case .orderUnknown, .stopKeyword: return "warn"
        case .sessionInvalid, .failed, .limited: return "error"
        default: return "idle"
        }
    }
}

/// 单个抢购账号，字段与安卓 Account 一致，多账号独立商品 / Cookie / 定时。
struct Account: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String = ""
    /// 用户备注（可留空，显示昵称留空时用备注作为显示名）
    var remark: String? = nil
    var session: String = ""
    var productId: String = ""
    var productTitle: String = ""
    /// 已选商品开抢时刻（服务器 epoch 毫秒）
    var productStartAt: Int64 = 0
    /// 登录接口返回的 data 对象 JSON，用于 H5 页面恢复 localStorage tdx-Login
    var userJson: String = ""
    var phone: String = ""
    var password: String = ""
    var state: AccountState = .idle
    /// 定时目标（开抢前 3 秒，服务器 epoch 毫秒）
    var targetServerAt: Int64 = 0
    var statusNote: String = ""

    init(id: UUID = UUID(), name: String = "", session: String = "", productId: String = "") {
        self.id = id
        self.name = name
        self.session = session
        self.productId = productId
    }

    var hasSession: Bool { !session.isEmpty }
    var hasPassword: Bool { !phone.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty }
    var displayProduct: String { productTitle.isEmpty ? "商品 \(productId)" : productTitle }
}

/// 定时任务快照：应用重启 / 后台恢复后按它重建等待与本地通知。
/// 手动定时每账号最多 2 个；关键词命中的优先定时（priority = true）按时间排序，不占手动 2 个上限。
struct ScheduledJob: Codable, Identifiable, Equatable {
    var id: String { "\(accountID.uuidString)-\(targetServerAt)" }
    var accountID: UUID
    var label: String
    var productID: String
    var productTitle: String
    /// 开抢时刻 - 3 秒（服务器 epoch 毫秒）
    var targetServerAt: Int64
    var durationSec: Int
    var createdAt: Date
    /// 是否来自「关键词命中自动定时」（优先定时，不占每账号 2 个手动定时上限）
    var priority: Bool? = nil

    var isPriority: Bool { priority == true }
    var startServerAt: Int64 { targetServerAt + DXConfig.earlyMs }
    var recheckServerAt: Int64 { startServerAt - DXConfig.recheckLeadMs }
}

struct Product: Codable, Identifiable, Equatable {
    var id: String { tId }
    var tId: String
    var paId: Int64
    var title: String
    var imgUrl: String
    var price: Double
    var currentPrice: Double
    var sellType: Int
    var startAtMs: Int64
    var startRaw: String
    var taskCount: Int
    var remainCount: Int
    var isRemain: Bool

    var imageURL: URL? {
        guard !imgUrl.isEmpty else { return nil }
        if imgUrl.hasPrefix("http") { return URL(string: imgUrl) }
        return URL(string: DXConfig.baseURL + (imgUrl.hasPrefix("/") ? "" : "/") + imgUrl)
    }

    /// sell_type 1 = 进行中，2 = 即将开始（预告）
    var isOngoing: Bool { sellType == 1 }
    var phaseText: String { isOngoing ? "进行中" : "即将开始" }
}

struct LogLine: Codable, Identifiable, Equatable {
    var id: UUID
    var account: String
    var text: String
    var stamp: String

    init(account: String, text: String, stamp: String) {
        self.id = UUID()
        self.account = account
        self.text = text
        self.stamp = stamp
    }
}

/// 站点返回的「近30天抢购已达上限」限制：untilMs 为该日期北京时间 0 点，此之前账号不参与任何抢购活动
struct DXGrabLimit: Codable, Equatable {
    var message: String = ""
    /// 恢复可抢的时间（服务器时钟域毫秒，通常为提示日期 00:00:00）
    var untilMs: Int64 = 0
    /// 检测到限制的时间
    var detectedAt: Int64 = 0

    /// 提示日期 yyyy-MM-dd（北京时间）
    var untilDateText: String { DXConfig.formatLimitDate(untilMs) }

    /// 距恢复还有多久的可读文案
    func remainingText(now: Int64) -> String {
        let left = untilMs - now
        guard left > 0 else { return "已恢复" }
        let days = left / 86_400_000
        let hours = (left % 86_400_000) / 3_600_000
        if days > 0 { return hours > 0 ? "\(days) 天 \(hours) 小时后" : "\(days) 天后" }
        let mins = max(1, (left % 3_600_000) / 60_000)
        return "\(hours) 小时 \(mins) 分钟后"
    }
}

/// 关键词提醒配置（随 dx_state.json 一起持久化）
struct DXAlertSettings: Codable, Equatable {
    /// 是否开启关键词提醒
    var enabled: Bool = true
    /// 用户添加的多个关键词（标题包含任意一个即命中）
    var keywords: [String] = []
    /// PushPlus 推送加 token（留空则只发本地通知）
    var pushplusToken: String = ""
    /// 上次检测时间（服务器毫秒）
    var lastCheckAt: Int64 = 0
    /// 上次检测结果摘要
    var lastCheckSummary: String = ""
    /// 上次 PushPlus 推送时间与结果
    var lastPushAt: Int64 = 0
    var lastPushResult: String = ""
    /// 上次检测命中的商品（界面展示）
    var lastMatches: [DXAlertMatch] = []
    /// 已经提醒过的商品 tId，避免每半小时重复推送同一商品
    var notifiedIds: [String] = []
    /// 命中关键词的商品是否自动为指定账号定时抢购（大熊 / 石榴共用）
    var autoScheduleEnabled: Bool = false
    /// 参与自动定时的 大熊账号 UUID 字符串
    var autoDXAccountIDs: [String] = []
    /// 参与自动定时的 石榴账号 UUID 字符串
    var autoSLAccountIDs: [String] = []
    /// 已经尝试过自动定时的命中商品 tId（避免重复定时）
    var autoHandledIds: [String] = []
    /// 检测间隔（分钟，1–720；默认 30）
    var checkIntervalMin: Int = 30
    /// 检测时段开始（当天 0 点起的分钟数，默认 06:00 = 360）
    var activeStartMinute: Int = 6 * 60
    /// 检测时段结束（当天 0 点起的分钟数，默认 23:00 = 1380）
    var activeEndMinute: Int = 23 * 60

    init() {}

    enum CodingKeys: String, CodingKey {
        case enabled, keywords, pushplusToken, lastCheckAt, lastCheckSummary
        case lastPushAt, lastPushResult, lastMatches, notifiedIds
        case autoScheduleEnabled, autoDXAccountIDs, autoSLAccountIDs, autoHandledIds
        case checkIntervalMin, activeStartMinute, activeEndMinute
    }

    /// 兼容旧版 dx_state.json：缺失的新字段使用默认值
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        pushplusToken = try c.decodeIfPresent(String.self, forKey: .pushplusToken) ?? ""
        lastCheckAt = try c.decodeIfPresent(Int64.self, forKey: .lastCheckAt) ?? 0
        lastCheckSummary = try c.decodeIfPresent(String.self, forKey: .lastCheckSummary) ?? ""
        lastPushAt = try c.decodeIfPresent(Int64.self, forKey: .lastPushAt) ?? 0
        lastPushResult = try c.decodeIfPresent(String.self, forKey: .lastPushResult) ?? ""
        lastMatches = try c.decodeIfPresent([DXAlertMatch].self, forKey: .lastMatches) ?? []
        notifiedIds = try c.decodeIfPresent([String].self, forKey: .notifiedIds) ?? []
        autoScheduleEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoScheduleEnabled) ?? false
        autoDXAccountIDs = try c.decodeIfPresent([String].self, forKey: .autoDXAccountIDs) ?? []
        autoSLAccountIDs = try c.decodeIfPresent([String].self, forKey: .autoSLAccountIDs) ?? []
        autoHandledIds = try c.decodeIfPresent([String].self, forKey: .autoHandledIds) ?? []
        checkIntervalMin = try c.decodeIfPresent(Int.self, forKey: .checkIntervalMin) ?? 30
        activeStartMinute = try c.decodeIfPresent(Int.self, forKey: .activeStartMinute) ?? 6 * 60
        activeEndMinute = try c.decodeIfPresent(Int.self, forKey: .activeEndMinute) ?? 23 * 60
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(keywords, forKey: .keywords)
        try c.encode(pushplusToken, forKey: .pushplusToken)
        try c.encode(lastCheckAt, forKey: .lastCheckAt)
        try c.encode(lastCheckSummary, forKey: .lastCheckSummary)
        try c.encode(lastPushAt, forKey: .lastPushAt)
        try c.encode(lastPushResult, forKey: .lastPushResult)
        try c.encode(lastMatches, forKey: .lastMatches)
        try c.encode(notifiedIds, forKey: .notifiedIds)
        try c.encode(autoScheduleEnabled, forKey: .autoScheduleEnabled)
        try c.encode(autoDXAccountIDs, forKey: .autoDXAccountIDs)
        try c.encode(autoSLAccountIDs, forKey: .autoSLAccountIDs)
        try c.encode(autoHandledIds, forKey: .autoHandledIds)
        try c.encode(checkIntervalMin, forKey: .checkIntervalMin)
        try c.encode(activeStartMinute, forKey: .activeStartMinute)
        try c.encode(activeEndMinute, forKey: .activeEndMinute)
    }

    /// 去掉空白、去重（不区分大小写）后的关键词
    var cleanedKeywords: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in keywords {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else { continue }
            let lower = k.lowercased()
            if seen.contains(lower) { continue }
            seen.insert(lower)
            out.append(k)
        }
        return out
    }

    /// 检测间隔（1–720 分钟）
    var clampedIntervalMin: Int { max(1, min(720, checkIntervalMin)) }
    var clampedStartMinute: Int { max(0, min(1439, activeStartMinute)) }
    var clampedEndMinute: Int { max(0, min(1439, activeEndMinute)) }
    /// 检测时段文案，如 06:00–23:00
    var timeRangeText: String {
        let s = clampedStartMinute, e = clampedEndMinute
        if s == e { return "全天" }
        return String(format: "%02d:%02d–%02d:%02d", s / 60, s % 60, e / 60, e % 60)
    }
    /// 频率文案，如 每 30 分钟
    var intervalText: String { "每 \(clampedIntervalMin) 分钟" }

    /// 参与自动定时的大熊账号 UUID 集合
    var autoDXIDs: Set<UUID> { Set(autoDXAccountIDs.compactMap { UUID(uuidString: $0) }) }
    /// 参与自动定时的石榴账号 UUID 集合
    var autoSLIDs: Set<UUID> { Set(autoSLAccountIDs.compactMap { UUID(uuidString: $0) }) }
}

/// 一条关键词命中的即将开始商品
struct DXAlertMatch: Codable, Equatable, Identifiable {
    var tId: String
    var title: String
    var startAtMs: Int64
    var keyword: String
    /// 来源模块：nil / "dx" = 大熊抢购；"sl" = 石榴抢购（旧数据没有该字段，保持可选以兼容解码）
    var module: String? = nil
    var id: String { tId }
    var isShiLiu: Bool { module == "sl" }
}

enum GrabResult: Equatable {
    case success(title: String, imageURL: String)
    case orderUnknown(String)
    case sessionInvalid
    case stopKeyword(String)
    /// 站点提示「任务抢光了，下次再来吧」等：本次未抢到，任务结束
    case soldOut(String)
    case timeout
    case cancelled
    case error(String)
    /// 站点提示近30天抢购已达上限
    case accountLimit(DXGrabLimit)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

enum SessionState: Equatable {
    case valid
    case invalid
    case unknown
}

struct LoginResult: Equatable {
    var ok: Bool = false
    var session: String = ""
    var userID: Int64 = 0
    var username: String = ""
    var userJson: String = ""
    var message: String = ""
}

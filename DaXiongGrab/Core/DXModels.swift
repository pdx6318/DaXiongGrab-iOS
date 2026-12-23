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
        }
    }

    var colorName: String {
        switch self {
        case .scheduled, .waiting: return "info"
        case .running: return "running"
        case .success: return "success"
        case .orderUnknown, .stopKeyword: return "warn"
        case .sessionInvalid, .failed: return "error"
        default: return "idle"
        }
    }
}

/// 单个抢购账号，字段与安卓 Account 一致，多账号独立商品 / Cookie / 定时。
struct Account: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String = ""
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
struct ScheduledJob: Codable, Identifiable, Equatable {
    /// 与账号 id 相同，一个账号同时只有一个待执行定时
    var id: UUID { accountID }
    var accountID: UUID
    var label: String
    var productID: String
    var productTitle: String
    /// 开抢时刻 - 3 秒（服务器 epoch 毫秒）
    var targetServerAt: Int64
    var durationSec: Int
    var createdAt: Date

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
    case timeout
    case cancelled
    case error(String)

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

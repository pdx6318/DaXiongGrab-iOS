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

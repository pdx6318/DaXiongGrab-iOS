import Foundation

/// 石榴账号：本地 id（UUID）用于关联任务；serverId 为站点账号ID（接口 body 的 id）；session 为 PHPSESSID
struct SLAccount: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var remark: String = ""
    var serverId: Int64 = 0
    var session: String = ""
    var nickname: String = ""
    var phone: String = ""
    var password: String = ""

    var hasSession: Bool { !session.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var hasPassword: Bool {
        !phone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }
    var isReady: Bool { hasSession && serverId > 0 }

    var statusText: String {
        if isReady { return "已就绪" }
        if serverId > 0 { return "缺Cookie" }
        if hasSession { return "缺账号ID" }
        return "未登录"
    }
    var statusColorName: String {
        if isReady { return "success" }
        return "warn"
    }
}

/// 0元抢购专区商品（/api/Activity/lowPrice）
struct SLZeroProduct: Codable, Identifiable, Equatable {
    var id: Int64 = 0
    var type: Int = 0
    var state: Int = 0
    var stock: Int = 0
    var title: String = ""
    var img: String = ""
    var platform: String = ""
    var uPrice: String = ""
    var rPayment: String = ""
    var dPrice: String = ""
    var gold: String = ""

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未命名商品" : t
    }
    /// 优先展示实际支付价；为 0 或空时展示原价
    var priceText: String {
        let r = rPayment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty && r != "0" && r != "0.00" { return r }
        let u = uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        return u.isEmpty ? "0.00" : u
    }
    var imageURL: URL? { SLConfig.imageURL(img) }

    /// 抢购秒杀（/api/Index/wxIndex）：d_price 是补贴价，r_payment 是补贴金额（原价 - 补贴金额 = 补贴价）
    /// 站点在补贴后 0 元时 d_price 返回 "0.00"，此时补贴价就是 0，不能再回退成补贴金额
    var seckillPriceText: String {
        let d = dPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty, let dv = Double(d), dv > 0 { return d }
        let u = uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = rPayment.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uv = Double(u), let rv = Double(r) {
            let val = max(0, ((uv - rv) * 100).rounded() / 100)
            if val <= 0 { return "0" }
            var s = String(format: "%.2f", val)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        }
        if !d.isEmpty { return "0" }
        return priceText
    }

    /// 补贴金额文案（去掉多余的 0，如 52.20 → 52.2）；无补贴返回 nil
    var subsidyText: String? {
        let r = rPayment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty, let v = Double(r), v > 0 else { return nil }
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

/// 试用活动商品（/api/Activity/activityTrial）
struct SLTrialProduct: Codable, Identifiable, Equatable {
    var id: Int64 = 0
    var title: String = ""
    var img: String = ""
    var platform: String = ""
    var uPrice: String = ""
    var rPayment: String = ""
    var stock: Int = 0
    var state: Int = 0
    var type: Int = 0

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未命名商品" : t
    }
    var priceText: String {
        let r = rPayment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty { return r }
        let u = uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        return u.isEmpty ? "0.00" : u
    }
    var imageURL: URL? { SLConfig.imageURL(img) }
}

/// 商品详情（/api/Activity/activityView，含 count_down 距下一波放库存秒数）
struct SLActivityDetail: Equatable, Sendable {
    var ok: Bool = false
    var message: String = ""
    var activityId: Int64 = 0
    var type: Int = 0
    var state: Int = 0
    var stock: Int = 0
    var countStock: Int = 0
    var countDown: Int64 = 0
    var serverDateMs: Int64 = 0
    var title: String = ""
    var img: String = ""
    var platform: String = ""
    var uPrice: String = ""
    var rPayment: String = ""
    var transformState: Int = 0
    var transformTime: String = ""
    var orderTrialId: Int64 = 0
    var trialRobState: Int = 0
    var orderTrialDayState: Int = 0
    var valueAddedFou: Int = 0

    /// 站点要求的申请整点（0-23 小时），解析不到返回 -1
    var requiredApplyHour: Int { SLConfig.parseHourToken(transformTime) }
}

/// 0元抢购预约任务：targetAt 为服务器时钟域（Date + count_down + 偏移秒），只用选定的账号抢购
struct SLGrabTask: Codable, Identifiable, Equatable {
    var activityId: Int64 = 0
    var title: String = ""
    var img: String = ""
    var platform: String = ""
    var price: String = ""
    var targetAt: Int64 = 0
    var offsetSec: Int = SLConfig.defaultGrabOffsetSec
    var accountIDs: [UUID] = []
    var createdAt: Int64 = 0

    var id: Int64 { activityId }
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "商品#\(activityId)" : t
    }
}

/// 批量申请粘贴的账号（不写入 App 账号列表，随定时任务一并保存）
struct SLTrialBatchAccount: Codable, Equatable, Sendable {
    var name: String = ""
    var serverId: Int64 = 0
    var session: String = ""

    var label: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "ID \(serverId)" : "\(n)（\(serverId)）"
    }
}

/// 定时申请任务（按商品聚合，同商品只保留一条，多账号合并）
struct SLTrialJob: Codable, Identifiable, Equatable {
    var activityId: Int64 = 0
    var accountIDs: [UUID] = []
    var batchAccounts: [SLTrialBatchAccount]? = nil
    var title: String = ""
    var img: String = ""
    var platform: String = ""
    var price: String = ""
    var targetAt: Int64 = 0
    var lastMsg: String = ""

    var id: Int64 { activityId }
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "商品#\(activityId)" : t
    }
}

/// 待提交订单（/api/Order/index type=1）
struct SLPendingOrder: Codable, Identifiable, Equatable {
    var id: Int64 = 0
    var type: Int = 0
    var state: Int = 0
    var platform: String = ""
    var title: String = ""
    var img: String = ""
    var price: String = ""
    var actualPrice: String = ""
    var addtime: String = ""
    var shopName: String = ""
    /// 距订单关闭剩余秒数（列表接口不返回，巡检时另查 orderView 补上；0 表示未知）
    var countDown: Int64 = 0

    var remainingMinutes: Int {
        if countDown <= 0 { return 0 }
        return max(1, Int(ceil(Double(countDown) / 60.0)))
    }
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未命名商品" : t
    }
}

/// 0元抢购单账号结果
struct SLGrabOutcome: Equatable {
    enum Outcome: Equatable {
        case success, cooldown, unpaid, noTicket, already, soldOut, authExpired, failed
    }

    var outcome: Outcome = .failed
    var msg: String = ""
    var orderId: String = ""
    /// 订单提交时限（秒），来自 robOrder 响应 data.order_time_out（实测 1200）
    var orderTimeOutSec: Int = 0

    var isSuccess: Bool { outcome == .success }
    var isCooldown: Bool { outcome == .cooldown }
    var isAuthExpired: Bool { outcome == .authExpired }

    var cooldownSeconds: Int { SLConfig.parseCooldownSeconds(msg) }

    var brief: String {
        switch outcome {
        case .success:
            var s = "抢购成功" + (orderId.isEmpty ? "" : "，订单号 \(orderId)")
            if orderTimeOutSec > 0 {
                let m = max(1, Int(ceil(Double(orderTimeOutSec) / 60.0)))
                s += "（提交时限约 \(m) 分钟，超时订单自动关闭）"
            }
            return s
        case .cooldown: return "触发冷却：\(msg)"
        case .unpaid: return "有未付款订单，需先处理待提交订单：\(msg)"
        case .noTicket: return "无入场券/未绑定：\(msg)"
        case .already: return "已抢购过：\(msg)"
        case .soldOut: return "已抢完：\(msg)"
        case .authExpired: return "登录失效：\(msg)"
        case .failed: return msg.isEmpty ? "抢购失败" : msg
        }
    }
}

/// 单次试用申请（一个账号 × 一个商品）的结果
struct SLApplyResult: Equatable {
    enum Outcome: Equatable {
        case success, midnight, authExpired, failed
    }

    var outcome: Outcome = .failed
    var msg: String = ""

    var isSuccess: Bool { outcome == .success }

    var brief: String {
        switch outcome {
        case .success: return msg.isEmpty ? "申请成功" : "申请成功（\(msg)）"
        case .midnight: return "需按站点要求定时申请" + (msg.isEmpty ? "" : "（\(msg)）")
        case .authExpired: return "登录失效" + (msg.isEmpty ? "" : "（\(msg)）")
        case .failed: return msg.isEmpty ? "申请失败" : msg
        }
    }

    var successExtra: String {
        if !msg.isEmpty && msg.lowercased() != "success" && !msg.contains("成功") { return "：\(msg)" }
        return ""
    }
}

struct SLAccountOutcome: Equatable {
    var name: String
    var result: SLApplyResult
}

struct SLApplySummary {
    var success: Int = 0
    var scheduled: Int = 0
    var failed: Int = 0
    var outcomes: [SLAccountOutcome] = []
}

struct SLLogLine: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var account: String = ""
    var text: String = ""
    var stamp: String = ""
}

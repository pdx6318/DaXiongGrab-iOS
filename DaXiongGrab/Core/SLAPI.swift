import Foundation

enum SLAPIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

struct SLLoginResult {
    var ok: Bool = false
    var userId: Int64 = 0
    var session: String = ""
    var username: String = ""
    var message: String = ""
}

struct SLUserInfo {
    var ok: Bool = false
    var userId: Int64 = 0
    var name: String = ""
    var message: String = ""
}

/// 16惠选（6.16huixuan.com）接口封装，对齐安卓 ApiClient。
/// 响应统一 {code,msg,data,count}：code==1 成功，code==0 业务错误，code==-200 登录失效。
enum SLAPI {
    private struct SLRaw {
        let status: Int
        let text: String
        let serverDateMs: Int64
        let localMidMs: Int64
        let setCookies: [String]
    }

    private static let connectTimeout: TimeInterval = 8.0
    private static let readTimeout: TimeInterval = 12.0

    // MARK: - 基础请求

    static func headers(session: String?) -> [String: String] {
        var h: [String: String] = [
            "Accept": SLConfig.accept,
            "Origin": SLConfig.origin,
            "User-Agent": SLConfig.userAgent,
            "Referer": SLConfig.referer,
            "Accept-Language": SLConfig.acceptLanguage,
            "Connection": "keep-alive"
        ]
        if let s = session?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            h["Cookie"] = "\(SLConfig.cookieName)=\(s)"
        }
        return h
    }

    private static func rawPost(path: String, body: String, session: String?, timeout: TimeInterval) async throws -> SLRaw {
        guard let url = URL(string: SLConfig.baseURL + path) else { throw SLAPIError.message("请求地址无效") }
        do {
            let resp = try await DXNetwork.post(url: url, body: body, headers: headers(session: session),
                                                contentType: SLConfig.contentType, timeout: timeout)
            return SLRaw(status: resp.status, text: resp.text, serverDateMs: resp.serverDateMs ?? 0,
                         localMidMs: resp.localMidMs, setCookies: resp.setCookies)
        } catch {
            throw SLAPIError.message("网络异常：\(error.localizedDescription)")
        }
    }

    private static func parseObject(_ text: String) -> [String: Any]? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let data = t.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func intVal(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
        return 0
    }

    private static func int64Val(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
        return 0
    }

    private static func strVal(_ v: Any?) -> String {
        if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.lowercased() == "null" ? "" : t
        }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func firstPositiveLong(_ o: [String: Any], keys: [String]) -> Int64 {
        for key in keys {
            guard let v = o[key] else { continue }
            if let n = v as? NSNumber, n.int64Value > 0 { return n.int64Value }
            if let s = v as? String, let parsed = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                return parsed
            }
        }
        return 0
    }

    private static let nameKeys = ["username", "user_name", "userName", "nickname", "nick_name", "nickName", "nick",
                                   "account", "user_account", "real_name", "realName", "name"]

    /// 判断是否真的是手机号（只过滤 11 位手机号 / 脱敏手机号；允许站点昵称是纯数字）
    private static func isPhoneValue(_ value: String) -> Bool {
        let compact = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard !compact.isEmpty else { return false }
        if compact.range(of: "^(\\+?86)?1[3-9]\\d{9}$", options: .regularExpression) != nil { return true }
        if compact.range(of: "^(\\+?86)?1[3-9]\\d[*xX]{4}\\d{4}$", options: .regularExpression) != nil { return true }
        return false
    }

    private static func firstNonPhoneName(_ o: [String: Any]) -> String {
        for key in nameKeys {
            guard let raw = o[key] else { continue }
            let v = strVal(raw)
            if v.isEmpty { continue }
            if isPhoneValue(v) { continue }
            return v
        }
        return ""
    }

    /// 从用户信息对象（含 user/userinfo/member 子对象）里提取昵称
    private static func extractName(from data: [String: Any]) -> String {
        var name = firstNonPhoneName(data)
        if name.isEmpty {
            for key in ["user", "userinfo", "userInfo", "member"] {
                if let sub = data[key] as? [String: Any] {
                    name = firstNonPhoneName(sub)
                    if !name.isEmpty { break }
                }
            }
        }
        return name
    }

    // MARK: - 登录 / 用户信息

    /// 手机号 + 密码登录：POST /api/Login/login {"phone","password"}
    static func login(phone: String, password: String) async -> SLLoginResult {
        var res = SLLoginResult()
        let p = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !password.isEmpty else {
            res.message = "请输入手机号和密码"
            return res
        }
        do {
            let raw = try await rawPost(path: SLConfig.pathLogin, body: SLConfig.buildLoginBody(phone: p, password: password),
                                        session: nil, timeout: readTimeout)
            guard (200..<300).contains(raw.status) else {
                res.message = "HTTP \(raw.status)"
                return res
            }
            guard let root = parseObject(raw.text) else {
                res.message = "响应解析失败"
                return res
            }
            let code = intVal(root["code"])
            let msg = strVal(root["msg"])
            if code != 1 {
                res.message = msg.isEmpty ? "code=\(code)" : msg
                return res
            }
            let data = root["data"] as? [String: Any] ?? [:]
            res.userId = firstPositiveLong(data, keys: ["id", "user_id", "userId", "uid"])
            res.username = firstNonPhoneName(data)
            res.session = DXNetwork.sessionFromCookies(raw.setCookies)
            if res.session.isEmpty { res.session = SLConfig.normalizeSession(strVal(data["PHPSESSID"])) }
            if res.session.isEmpty { res.session = SLConfig.normalizeSession(strVal(data["session"])) }
            if res.session.isEmpty {
                res.message = "登录成功但未返回会话 Cookie"
                return res
            }
            if res.userId <= 0 {
                res.message = "登录成功但未返回账号ID"
                return res
            }
            res.ok = true
            return res
        } catch {
            res.message = error.localizedDescription
            return res
        }
    }

    /// 用 PHPSESSID 调 /api/UserInfo/userInfo 识别账号ID 与昵称；任何失败返回 ok=false
    static func fetchUserInfo(session: String) async -> SLUserInfo {
        var info = SLUserInfo()
        if session.isEmpty {
            info.message = "缺少 PHPSESSID"
            return info
        }
        do {
            let raw = try await rawPost(path: SLConfig.pathUserInfo, body: "{}", session: session, timeout: 8.0)
            guard let root = parseObject(raw.text) else {
                info.message = (200..<300).contains(raw.status) ? "响应解析失败" : "HTTP \(raw.status)"
                return info
            }
            let code = intVal(root["code"])
            let msg = strVal(root["msg"])
            if code != 1 {
                info.message = msg.isEmpty ? "code=\(code)" : msg
                return info
            }
            let data = root["data"] as? [String: Any] ?? [:]
            var uid = firstPositiveLong(data, keys: ["id", "user_id", "userId", "uid"])
            var name = firstNonPhoneName(data)
            if uid <= 0 || name.isEmpty {
                for key in ["user", "userinfo", "userInfo", "member"] {
                    if let sub = data[key] as? [String: Any] {
                        if uid <= 0 { uid = firstPositiveLong(sub, keys: ["id", "user_id", "userId", "uid"]) }
                        if name.isEmpty { name = firstNonPhoneName(sub) }
                    }
                }
            }
            // userInfo 没给昵称时，再用 H5 个人对象接口补一次
            if name.isEmpty && uid > 0 {
                if let hRaw = try? await rawPost(path: SLConfig.pathH5UserInfo,
                                                 body: SLConfig.buildH5UserBody(userId: uid),
                                                 session: session, timeout: 8.0),
                   let hRoot = parseObject(hRaw.text), intVal(hRoot["code"]) == 1 {
                    if let hData = hRoot["data"] as? [String: Any] {
                        name = extractName(from: hData)
                    }
                }
            }
            info.userId = uid
            info.name = name
            info.ok = uid > 0
            if !info.ok { info.message = "未返回账号ID" }
            return info
        } catch {
            info.message = error.localizedDescription
            return info
        }
    }

    /// H5 个人对象（/api/UserInfo/index），用于在 WebView 打开 H5 前写入 localStorage.userH5
    static func fetchH5User(session: String, userId: Int64) async -> String {
        let fallback = "{\"id\":\(userId),\"userId\":\(userId)}"
        if session.isEmpty || userId <= 0 { return fallback }
        do {
            let raw = try await rawPost(path: SLConfig.pathH5UserInfo, body: SLConfig.buildH5UserBody(userId: userId),
                                        session: session, timeout: 8.0)
            guard let root = parseObject(raw.text), intVal(root["code"]) == 1,
                  let data = root["data"] as? [String: Any] else { return fallback }
            var merged = data
            merged["id"] = NSNumber(value: userId)
            merged["userId"] = NSNumber(value: userId)
            guard let out = try? JSONSerialization.data(withJSONObject: merged, options: []),
                  let json = String(data: out, encoding: .utf8) else { return fallback }
            // 转义 </ 防止提前闭合 script
            return json.replacingOccurrences(of: "</", with: "<\\/")
        } catch {
            return fallback
        }
    }

    // MARK: - 试用列表 / 申请

    /// 试用活动列表（匿名也可访问；账号 Cookie 异常时退回匿名再取一次）
    static func fetchTrialList(session: String?, pageIndex: Int, pageSize: Int) async throws -> (items: [SLTrialProduct], total: Int) {
        do {
            return try await fetchTrialListOnce(session: session, pageIndex: pageIndex, pageSize: pageSize)
        } catch {
            if let s = session, !s.isEmpty {
                return try await fetchTrialListOnce(session: nil, pageIndex: pageIndex, pageSize: pageSize)
            }
            throw error
        }
    }

    private static func fetchTrialListOnce(session: String?, pageIndex: Int, pageSize: Int) async throws -> (items: [SLTrialProduct], total: Int) {
        let raw = try await rawPost(path: SLConfig.pathTrialList,
                                    body: SLConfig.buildTrialListBody(userId: 0, pageIndex: pageIndex, pageSize: pageSize),
                                    session: session, timeout: readTimeout)
        guard (200..<300).contains(raw.status) else { throw SLAPIError.message("HTTP \(raw.status)") }
        guard let root = parseObject(raw.text) else { throw SLAPIError.message("响应解析失败") }
        let code = intVal(root["code"])
        if code != 1 {
            let msg = strVal(root["msg"])
            throw SLAPIError.message(msg.isEmpty ? "code=\(code)" : msg)
        }
        var items: [SLTrialProduct] = []
        let data = root["data"] as? [String: Any] ?? [:]
        let arr = data["activity"] as? [[String: Any]] ?? []
        for o in arr {
            var p = SLTrialProduct()
            p.id = int64Val(o["id"])
            p.title = strVal(o["title"])
            p.img = strVal(o["img"])
            p.platform = strVal(o["platform"])
            p.uPrice = strVal(o["u_price"])
            p.rPayment = strVal(o["r_payment"])
            p.stock = intVal(o["stock"])
            p.state = intVal(o["state"])
            p.type = intVal(o["type"])
            if p.id > 0 { items.append(p) }
        }
        let total = max(intVal(root["count"]), items.count)
        return (items, total)
    }

    /// 申请试用（/api/RobOrder/robOrderTrial）
    static func apply(session: String, accountId: Int64, activityId: Int64) async -> SLApplyResult {
        if session.isEmpty { return SLApplyResult(outcome: .failed, msg: "缺少 PHPSESSID") }
        if accountId <= 0 { return SLApplyResult(outcome: .failed, msg: "缺少账号ID") }
        let raw: SLRaw
        do {
            raw = try await rawPost(path: SLConfig.pathApply, body: SLConfig.buildApplyBody(accountId: accountId, activityId: activityId),
                                    session: session, timeout: readTimeout)
        } catch {
            return SLApplyResult(outcome: .failed, msg: error.localizedDescription)
        }
        if !(200..<300).contains(raw.status) {
            return SLApplyResult(outcome: .failed, msg: "HTTP \(raw.status)")
        }
        let body = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return SLApplyResult(outcome: .failed, msg: "服务器返回为空") }
        guard let root = parseObject(body) else { return SLApplyResult(outcome: .failed, msg: "响应解析失败") }
        let code = intVal(root["code"])
        var msg = strVal(root["msg"])
        if msg.isEmpty, let d = root["data"] as? String { msg = d }
        if code == 1 { return SLApplyResult(outcome: .success, msg: msg) }
        if SLConfig.isMidnightMessage(msg) {
            return SLApplyResult(outcome: .midnight, msg: msg.isEmpty ? "提示 0 点后再来" : msg)
        }
        if SLConfig.isAuthMessage(code: code, msg: msg) {
            return SLApplyResult(outcome: .authExpired, msg: msg.isEmpty ? "请重新登录" : msg)
        }
        return SLApplyResult(outcome: .failed, msg: msg.isEmpty ? "code=\(code)" : msg)
    }

    // MARK: - 0元抢购列表 / 详情 / 下单

    static func fetchZeroList(session: String?, userId: Int64, pageIndex: Int, pageSize: Int, states: [Int]? = nil) async throws -> (items: [SLZeroProduct], total: Int) {
        let raw = try await rawPost(path: SLConfig.pathLowPrice,
                                    body: SLConfig.buildLowPriceBody(userId: userId, pageIndex: pageIndex, pageSize: pageSize, states: states),
                                    session: session, timeout: readTimeout)
        guard (200..<300).contains(raw.status) else { throw SLAPIError.message("HTTP \(raw.status)") }
        guard let root = parseObject(raw.text) else { throw SLAPIError.message("响应解析失败") }
        let code = intVal(root["code"])
        if code != 1 {
            let msg = strVal(root["msg"])
            throw SLAPIError.message(msg.isEmpty ? "code=\(code)" : msg)
        }
        var items: [SLZeroProduct] = []
        let data = root["data"] as? [String: Any] ?? [:]
        let arr = data["activity"] as? [[String: Any]] ?? []
        for o in arr {
            var p = SLZeroProduct()
            p.id = int64Val(o["id"])
            p.type = intVal(o["type"])
            p.state = intVal(o["state"])
            p.stock = intVal(o["stock"])
            p.title = strVal(o["title"])
            p.img = strVal(o["img"])
            p.platform = strVal(o["platform"])
            p.uPrice = strVal(o["u_price"])
            p.rPayment = strVal(o["r_payment"])
            p.dPrice = strVal(o["d_price"])
            p.gold = strVal(o["gold"])
            if p.id > 0 { items.append(p) }
        }
        let total = max(intVal(root["count"]), items.count)
        return (items, total)
    }

    /// 抢购秒杀列表（/api/Index/wxIndex，activityType=1）：state 0=全部 4=即将上线 5=进行中 6=还有机会
    /// 接口不返回总数，按返回条数是否达到 pageSize 判断是否还有下一页
    static func fetchSeckillList(state: Int, pageIndex: Int, pageSize: Int) async throws -> [SLZeroProduct] {
        let raw = try await rawPost(path: SLConfig.pathWxIndex,
                                    body: SLConfig.buildWxIndexBody(state: state, activityType: 1, pageIndex: pageIndex, pageSize: pageSize),
                                    session: nil, timeout: readTimeout)
        guard (200..<300).contains(raw.status) else { throw SLAPIError.message("HTTP \(raw.status)") }
        guard let root = parseObject(raw.text) else { throw SLAPIError.message("响应解析失败") }
        let code = intVal(root["code"])
        if code != 1 {
            let msg = strVal(root["msg"])
            throw SLAPIError.message(msg.isEmpty ? "code=\(code)" : msg)
        }
        var items: [SLZeroProduct] = []
        let data = root["data"] as? [String: Any] ?? [:]
        let arr = data["activity"] as? [[String: Any]] ?? []
        for o in arr {
            var p = SLZeroProduct()
            p.id = int64Val(o["id"])
            p.type = intVal(o["type"])
            p.state = intVal(o["state"])
            p.stock = intVal(o["stock"])
            p.title = strVal(o["title"])
            p.img = strVal(o["img"])
            p.platform = strVal(o["platform"])
            p.uPrice = strVal(o["u_price"])
            p.rPayment = strVal(o["r_payment"])
            p.dPrice = strVal(o["d_price"])
            p.gold = strVal(o["gold"])
            if p.id > 0 { items.append(p) }
        }
        return items
    }

    /// 商品详情（/api/Activity/activityView），含 serverDateMs 与 count_down
    static func fetchActivityDetail(session: String?, userId: Int64, activityId: Int64) async -> SLActivityDetail {
        var res = SLActivityDetail()
        res.activityId = activityId
        let raw: SLRaw
        do {
            raw = try await rawPost(path: SLConfig.pathActivityView,
                                    body: SLConfig.buildActivityViewBody(userId: userId, activityId: activityId),
                                    session: session, timeout: readTimeout)
        } catch {
            res.message = error.localizedDescription
            return res
        }
        res.serverDateMs = raw.serverDateMs
        guard (200..<300).contains(raw.status) else {
            res.message = "HTTP \(raw.status)"
            return res
        }
        guard let root = parseObject(raw.text) else {
            res.message = "响应解析失败"
            return res
        }
        let code = intVal(root["code"])
        if code != 1 {
            let msg = strVal(root["msg"])
            res.message = msg.isEmpty ? "code=\(code)" : msg
            return res
        }
        guard let x = root["data"] as? [String: Any] else {
            res.message = "未返回商品详情"
            return res
        }
        res.ok = true
        res.type = intVal(x["type"])
        res.state = intVal(x["state"])
        res.stock = intVal(x["stock"])
        res.countStock = intVal(x["count_stock"])
        res.countDown = int64Val(x["count_down"])
        res.title = strVal(x["title"])
        res.img = strVal(x["img"])
        res.platform = strVal(x["platform"])
        res.uPrice = strVal(x["u_price"])
        res.rPayment = strVal(x["r_payment"])
        res.transformState = intVal(x["transform_state"])
        res.transformTime = strVal(x["transform_time"])
        res.orderTrialId = int64Val(x["order_trial_id"])
        res.trialRobState = intVal(x["trial_rob_state"])
        res.orderTrialDayState = intVal(x["order_trial_day_state"])
        if let charge = x["charge_json"] as? [String: Any] {
            res.valueAddedFou = intVal(charge["value_added_services_fou"])
        }
        return res
    }

    /// 只读请求校准服务器时钟：多次采样 activityView 的 Date 头取最大估计，强制写入 DXClock
    static func syncServerClock(session: String?, userId: Int64, activityId: Int64) async -> Bool {
        let body = SLConfig.buildActivityViewBody(userId: userId, activityId: activityId)
        let gaps: [UInt64] = [70, 110, 90, 130, 80, 120, 95, 100]
        var best: Int64 = Int64.min
        var ok = false
        for index in 0...gaps.count {
            do {
                let raw = try await rawPost(path: SLConfig.pathActivityView, body: body, session: session, timeout: 6)
                if raw.serverDateMs > 0 && (200..<300).contains(raw.status) {
                    let est = raw.serverDateMs - raw.localMidMs
                    if abs(est) <= 12 * 3600 * 1000 {
                        best = max(best, est)
                        ok = true
                    }
                }
            } catch {
                // 忽略单次失败
            }
            if index < gaps.count {
                try? await Task.sleep(nanoseconds: gaps[index] * 1_000_000)
            }
        }
        guard ok else { return false }
        DXClock.shared.forceUpdate(best + 55)
        return true
    }

    /// 0元抢购下单（/api/RobOrder/robOrder）
    static func robOrder(session: String, accountId: Int64, activityId: Int64) async -> SLGrabOutcome {
        var res = SLGrabOutcome()
        if session.isEmpty { res.msg = "缺少 PHPSESSID"; return res }
        if accountId <= 0 { res.msg = "缺少账号ID"; return res }
        let raw: SLRaw
        do {
            raw = try await rawPost(path: SLConfig.pathRobOrder, body: SLConfig.buildRobOrderBody(userId: accountId, activityId: activityId),
                                    session: session, timeout: SLConfig.grabTimeout)
        } catch {
            res.msg = error.localizedDescription
            return res
        }
        let body = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (200..<300).contains(raw.status) else {
            res.msg = "HTTP \(raw.status)"
            return res
        }
        guard let root = parseObject(body) else {
            res.msg = body.isEmpty ? "服务器返回为空" : "响应解析失败"
            return res
        }
        let code = intVal(root["code"])
        let msg = strVal(root["msg"])
        res.msg = msg
        if code == 1 {
            res.outcome = .success
            if let data = root["data"] as? [String: Any] {
                var id = strVal(data["id"])
                if id == "0" { id = "" }
                res.orderId = id
                var timeout = intVal(data["order_time_out"])
                if timeout <= 0, let s = data["order_time_out"] as? String, let d = Double(s) {
                    timeout = Int(d.rounded())
                }
                res.orderTimeOutSec = max(0, timeout)
            }
            return res
        }
        if msg.contains("重复") {
            res.outcome = .already
        } else if msg.contains("未付款") || msg.contains("先付款") || msg.contains("待付款") {
            res.outcome = .unpaid
        } else if msg.contains("入场券") || msg.contains("资格") || msg.contains("未获得") || msg.contains("未绑定") || msg.contains("绑定") {
            res.outcome = .noTicket
        } else if msg.contains("抢完") || msg.contains("结束") || msg.contains("售罄") {
            res.outcome = .soldOut
        } else if SLConfig.isAuthMessage(code: code, msg: msg) {
            res.outcome = .authExpired
        } else if SLConfig.isCooldownMessage(msg) {
            res.outcome = .cooldown
        } else {
            res.outcome = .failed
        }
        return res
    }

    // MARK: - 待提交订单

    /// 待提交订单（/api/Order/index type=1）
    static func fetchPendingOrders(session: String, accountId: Int64, pageIndex: Int, pageSize: Int) async throws -> (items: [SLPendingOrder], total: Int) {
        let raw = try await rawPost(path: SLConfig.pathOrderIndex,
                                    body: SLConfig.buildOrderIndexBody(userId: accountId, type: 1, pageIndex: pageIndex, pageSize: pageSize),
                                    session: session, timeout: readTimeout)
        guard (200..<300).contains(raw.status) else { throw SLAPIError.message("HTTP \(raw.status)") }
        guard let root = parseObject(raw.text) else { throw SLAPIError.message("响应解析失败") }
        let code = intVal(root["code"])
        if code != 1 {
            let msg = strVal(root["msg"])
            throw SLAPIError.message(msg.isEmpty ? "code=\(code)" : msg)
        }
        var items: [SLPendingOrder] = []
        let data = root["data"] as? [String: Any] ?? [:]
        let arr = data["order"] as? [[String: Any]] ?? []
        for o in arr {
            var order = SLPendingOrder()
            order.id = int64Val(o["id"])
            order.type = intVal(o["type"])
            order.state = intVal(o["state"])
            order.platform = strVal(o["platform"])
            order.title = strVal(o["title"])
            order.img = strVal(o["img"])
            order.price = strVal(o["price"])
            order.actualPrice = strVal(o["actual_price"])
            order.addtime = strVal(o["addtime"])
            order.shopName = strVal(o["shop_name"])
            if order.id > 0 { items.append(order) }
        }
        let total = max(intVal(root["count"]), items.count)
        return (items, total)
    }

    /// 订单详情（/api/Order/orderView）：返回 state 与距订单关闭剩余秒数 count_down；失败返回 nil
    static func fetchOrderView(session: String, accountId: Int64, orderId: String) async -> (state: Int, countDown: Int64)? {
        let oid = Int64(orderId.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard oid > 0 else { return nil }
        do {
            let raw = try await rawPost(path: SLConfig.pathOrderView,
                                        body: SLConfig.buildOrderViewBody(userId: accountId, orderId: oid),
                                        session: session, timeout: readTimeout)
            guard (200..<300).contains(raw.status), let root = parseObject(raw.text), intVal(root["code"]) == 1,
                  let data = root["data"] as? [String: Any] else { return nil }
            return (intVal(data["state"]), int64Val(data["count_down"]))
        } catch {
            return nil
        }
    }
}

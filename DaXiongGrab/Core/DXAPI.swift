import Foundation

enum DXAPIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

/// /pa/index 分页结果
struct ProductPage {
    var items: [Product] = []
    var total: Int = 0
    var offsetMs: Int64?
}

/// 某商品对某个大熊账号是否可见可抢（站点带账号 Cookie 时会过滤商品列表）
enum DXProductVisibility: Equatable {
    /// 该账号能看到、能抢
    case visible
    /// 被站点规则过滤：该账号看不到，也抢不了
    case restricted
    /// Cookie 已过期 / 未登录
    case invalidSession
    /// 网络或接口异常，无法判断
    case unknown
}

/// 站点接口层，逐项对应安卓 v2.16.0 的 LoginApi / UserInfoFetcher / ProductApi / GrabEngine。
enum DXAPI {
    private static let nameKeys = [
        "username", "user_name", "userName", "account", "user_account",
        "nickname", "nick_name", "nickName", "nick",
        "real_name", "realName", "truename", "true_name", "name"
    ]

    // MARK: - 账号密码登录

    /// POST /sys/login?user=手机号&pwd=密码&platform=2c，body "{}"
    static func login(phone: String, password: String) async -> LoginResult {
        var res = LoginResult()
        let p = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !password.isEmpty else {
            res.message = "请输入手机号和密码"
            return res
        }
        var comps = URLComponents(string: DXConfig.baseURL + "/sys/login")!
        comps.queryItems = [
            URLQueryItem(name: "user", value: p),
            URLQueryItem(name: "pwd", value: password),
            URLQueryItem(name: "platform", value: "2c")
        ]
        guard let url = comps.url else {
            res.message = "登录地址生成失败"
            return res
        }
        DXNetwork.clearSiteCookies()
        do {
            let resp = try await DXNetwork.post(
                url: url, body: "{}",
                headers: DXNetwork.baseHeaders().merging(["Content-Type": "application/json"]) { _, new in new },
                timeout: DXConfig.connectTimeout
            )
            guard (200..<300).contains(resp.status) else {
                res.message = "HTTP \(resp.status)"
                return res
            }
            guard let root = dict(resp.text) else {
                res.message = "登录响应解析失败"
                return res
            }
            let error = root["error"] as? [String: Any]
            let errno = (error?["errno"] as? NSNumber)?.intValue ?? 0
            let data = root["data"] as? [String: Any]
            guard errno == 200, let data = data else {
                let umsg = error?["usermsg"] as? String ?? ""
                let emsg = error?["errmsg"] as? String ?? ""
                let tmsg = root["msg"] as? String ?? ""
                let msg = !umsg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? umsg
                    : (!emsg.isEmpty ? emsg : tmsg)
                res.message = msg.isEmpty ? "errno=\(errno)" : msg
                return res
            }
            var session = DXNetwork.sessionFromCookies(resp.setCookies)
            if session.isEmpty {
                for key in ["session", "session_id", "PHPSESSID", "phpsessid", "sid"] {
                    if let raw = data[key] as? String, let value = DXConfig.extractSessionValue(raw) {
                        session = value
                        break
                    }
                }
            }
            if session.isEmpty, let raw = root["session"] as? String,
               let value = DXConfig.extractSessionValue(raw) {
                session = value
            }
            guard !session.isEmpty else {
                res.message = "登录成功但未返回会话 Cookie，请改用网页登录 / 手动 Cookie"
                return res
            }
            res.ok = true
            res.session = session
            res.userID = (data["id"] as? NSNumber)?.int64Value ?? 0
            res.username = firstNonEmpty(in: data, keys: ["account", "username", "nickname", "name"])
            if let jsonData = try? JSONSerialization.data(withJSONObject: data, options: []),
               let json = String(data: jsonData, encoding: .utf8) {
                res.userJson = json
            }
            return res
        } catch {
            res.message = error.localizedDescription
            return res
        }
    }

    // MARK: - 用户名 / 会话复验

    /// GET /u/info
    static func checkSession(_ session: String) async -> SessionState {
        guard !session.isEmpty else { return .invalid }
        do {
            let resp = try await DXNetwork.get(
                url: URL(string: DXConfig.baseURL + "/u/info"),
                headers: DXNetwork.baseHeaders(cookie: DXConfig.formatCookie(session)),
                timeout: 1.5
            )
            if resp.status == 401 || resp.status == 403 || (300..<400).contains(resp.status) { return .invalid }
            guard resp.status == 200 else { return .unknown }
            guard let root = dict(resp.text) else { return .unknown }
            let error = root["error"] as? [String: Any]
            let errno = (error?["errno"] as? NSNumber)?.intValue ?? 0
            if errno == 431 { return .invalid }
            if error == nil || errno == 0 {
                if root["data"] != nil || !firstNonEmpty(in: root, keys: nameKeys).isEmpty { return .valid }
            }
            return .unknown
        } catch {
            return .unknown
        }
    }

    static func fetchDisplayName(_ session: String) async -> String {
        guard !session.isEmpty else { return "" }
        do {
            let resp = try await DXNetwork.get(
                url: URL(string: DXConfig.baseURL + "/u/info"),
                headers: DXNetwork.baseHeaders(cookie: DXConfig.formatCookie(session)),
                timeout: 4.0
            )
            guard resp.status == 200, let root = dict(resp.text) else { return "" }
            let error = root["error"] as? [String: Any]
            if (error?["errno"] as? NSNumber)?.intValue == 431 { return "" }
            let data = root["data"] as? [String: Any] ?? root
            var name = firstNonEmpty(in: data, keys: nameKeys)
            if name.isEmpty, let user = data["user"] as? [String: Any] {
                name = firstNonEmpty(in: user, keys: nameKeys)
            }
            if name.isEmpty {
                for key in ["userinfo", "userInfo"] {
                    if let info = data[key] as? [String: Any] {
                        name = firstNonEmpty(in: info, keys: nameKeys)
                        if !name.isEmpty { break }
                    }
                }
            }
            return name
        } catch {
            return ""
        }
    }

    // MARK: - 0元购预告

    /// 向 /pa/index 连续采样，只取响应头 Date 校准时钟。
    /// Date 只有整秒精度（被向下取整），单次采样最坏会偏差近 1 秒；在 1 秒多的时间窗内高频采样取最大值，
    /// 让采样点跨过整数秒边界，把时钟误差压到约 0.1 秒内。
    static func fetchServerOffset() async throws -> Int64 {
        let body = "{\"type\":2,\"is_family\":null,\"module_type\":1,\"page_no\":1,"
            + "\"page_size\":1,\"keywords\":\"\",\"status\":2}"
        // 采样间隔故意错开，避免每次都落在同一秒内同一相位
        let gapsMs: [Int64] = [70, 110, 90, 130, 80, 120, 95, 100, 140, 75, 105]
        var best: Int64?
        var lastError: Error =
            DXAPIError.message("服务器响应缺少时间信息")
        for index in 0..<(gapsMs.count + 1) {
            do {
                let resp = try await DXNetwork.post(
                    url: URL(string: DXConfig.baseURL + "/pa/index"),
                    body: body,
                    headers: DXNetwork.baseHeaders().merging(["Content-Type": "application/json; charset=utf-8"]) { _, new in new },
                    timeout: 2.5
                )
                if let serverDate = resp.serverDateMs {
                    // Date 为整秒向下取整 → 真实偏差 ∈ [D - localMid, D - localMid + 999ms]
                    let estimate = serverDate - resp.localMidMs
                    best = max(best ?? Int64.min, estimate)
                } else if best == nil {
                    lastError = DXAPIError.message("服务器响应缺少时间信息")
                }
            } catch {
                if best == nil { lastError = error }
            }
            if index < gapsMs.count {
                try? await Task.sleep(nanoseconds: UInt64(gapsMs[index]) * 1_000_000)
            }
        }
        guard let value = best else { throw lastError }
        // 采样窗约 1.1 秒，最小小数秒残差平均约 50~100ms；补偿半个采样间隔，避免系统性偏晚
        let compensated = value + 55
        guard abs(compensated) <= 12 * 3600 * 1000 else {
            throw DXAPIError.message("服务器时间偏差异常")
        }
        return compensated
    }

    static func fetchUpcoming(pageNo: Int, pageSize: Int) async throws -> (items: [Product], total: Int, offsetMs: Int64?) {
        let page = try await fetchProducts(status: 2, pageNo: pageNo, pageSize: pageSize)
        return (page.items, page.total, page.offsetMs)
    }

    /// 0元购商品列表通用查询（POST /pa/index）。
    /// status：1 = 进行中，2 = 即将开始；keywords 由服务端按标题模糊匹配（空字符串为不过滤）。
    /// 列表翻页时用响应头 Date 校准服务器时钟。
    /// session 非空时带上该账号 Cookie：站点会按账号过滤，只返回该账号能看到的商品。
    static func fetchProducts(status: Int, keywords: String = "", pageNo: Int, pageSize: Int, session: String = "",
                              preciseStart: Bool = true) async throws -> ProductPage {
        let kw = jsonEscape(keywords)
        let body = "{\"type\":2,\"is_family\":null,\"module_type\":1,\"page_no\":\(pageNo),"
            + "\"page_size\":\(pageSize),\"keywords\":\"\(kw)\",\"status\":\(status)}"
        let cookie = session.isEmpty ? nil : DXConfig.formatCookie(session)
        let resp = try await DXNetwork.post(
            url: URL(string: DXConfig.baseURL + "/pa/index"),
            body: body,
            headers: DXNetwork.baseHeaders(cookie: cookie).merging(["Content-Type": "application/json; charset=utf-8"]) { _, new in new },
            timeout: 10.0
        )
        let root = try parseRoot(resp.text)
        var page = ProductPage()
        let data = root["data"] as? [[String: Any]] ?? []
        for o in data {
            guard let p = parseProduct(o) else { continue }
            page.items.append(p)
        }
        page.total = (root["total_results"] as? NSNumber)?.intValue ?? 0
        if page.total < page.items.count { page.total = page.items.count }
        if let sd = resp.serverDateMs {
            let candidate = sd - resp.localMidMs
            page.offsetMs = abs(candidate) <= 12 * 3600 * 1000 ? candidate : nil
        }
        // 只有「即将开始」商品才需要精确到秒的开抢时间（进行中商品开抢时间已过，无需补全）
        if preciseStart && status == 2 {
            await enrichPreciseStart(&page.items, session: session)
        }
        return page
    }

    /// /pa/detail 返回的单行（只保留补全时间所需字段，便于并发任务传递）
    private struct DetailTimeRow: Sendable {
        let tId: String
        let paId: Int64
        let taskStart: String
        let remainCount: Int?
        let taskCount: Int?
        let isRemain: Bool?
    }

    /// 查询单个商品的详情（/pa/detail）。
    /// 注意：实测 `pa_id` 传逗号分隔的多个 ID 时服务端只返回第一个商品，必须按单个 pa_id 逐个查询。
    /// includeAllSellTypes = false 时带 sell_type=2，返回当前/即将开始轮次；
    /// true 时不带 sell_type，返回该 pa 的全部轮次（用于同 pa 多轮次的 t_id 匹配）。
    private static func fetchDetailTimeRows(paId: Int64, includeAllSellTypes: Bool, headers: [String: String]) async -> [DetailTimeRow]? {
        var body = "{\"pa_id\":\(paId),\"type\":\"mobile\""
        if !includeAllSellTypes { body += ",\"sell_type\":2" }
        body += "}"
        do {
            let resp = try await DXNetwork.post(
                url: URL(string: DXConfig.baseURL + "/pa/detail"),
                body: body,
                headers: headers,
                timeout: 8.0
            )
            let root = try parseRoot(resp.text)
            let rows = root["data"] as? [[String: Any]] ?? []
            var out: [DetailTimeRow] = []
            for row in rows {
                let tid = String((row["t_id"] as? NSNumber)?.int64Value ?? 0)
                let ts = (row["task_start"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                out.append(DetailTimeRow(
                    tId: tid,
                    paId: (row["pa_id"] as? NSNumber)?.int64Value ?? 0,
                    taskStart: ts,
                    remainCount: (row["remain_count"] as? NSNumber)?.intValue,
                    taskCount: (row["task_count"] as? NSNumber)?.intValue,
                    isRemain: (row["is_remain"] as? NSNumber).map { $0.intValue >= 1 }
                ))
            }
            return out
        } catch {
            return nil
        }
    }

    /// 列表接口 /pa/index 的 task_start 只精确到分钟（如 2026-12-24 14:33），
    /// 站点页面的「开始时间」精确到秒（如 14:33:13）。
    /// 对缺少秒数的即将开始商品，逐个调用 /pa/detail 补全精确到秒的开抢时间与库存。
    static func enrichPreciseStart(_ products: inout [Product], session: String = "") async {
        // 按 pa_id 分组：同一 pa 可能有多轮（多个 t_id）
        var groups: [Int64: [Int]] = [:]
        for (i, p) in products.enumerated() where p.sellType == 2 && p.paId > 0 && !DXConfig.hasSecondPrecision(p.startRaw) {
            groups[p.paId, default: []].append(i)
        }
        guard !groups.isEmpty else { return }
        let cookie = session.isEmpty ? nil : DXConfig.formatCookie(session)
        let headers = DXNetwork.baseHeaders(cookie: cookie).merging(["Content-Type": "application/json; charset=utf-8"]) { _, new in new }
        let paIds = Array(groups.keys)

        var rowsByTid: [String: DetailTimeRow] = [:]
        var rowsByPa: [Int64: [DetailTimeRow]] = [:]

        // 第一轮：带 sell_type=2 查当前/即将开始轮次，并发上限 8
        await withTaskGroup(of: (Int64, [DetailTimeRow]?).self) { group in
            let limit = 8
            var next = 0
            for _ in 0..<min(limit, paIds.count) {
                let pa = paIds[next]
                next += 1
                group.addTask { (pa, await fetchDetailTimeRows(paId: pa, includeAllSellTypes: false, headers: headers)) }
            }
            while let (pa, rows) = await group.next() {
                if let rows = rows {
                    rowsByPa[pa] = rows
                    for r in rows where r.tId != "0" { rowsByTid[r.tId] = r }
                }
                if next < paIds.count {
                    let pa2 = paIds[next]
                    next += 1
                    group.addTask { (pa2, await fetchDetailTimeRows(paId: pa2, includeAllSellTypes: false, headers: headers)) }
                }
            }
        }

        // 第二轮：同 pa 有多轮次时，第一轮可能只覆盖部分 t_id；用不带 sell_type 的查询拿全部轮次补齐
        var missingPAs: [Int64] = []
        for (pa, idxs) in groups {
            if !idxs.allSatisfy({ rowsByTid[products[$0].tId] != nil }) {
                missingPAs.append(pa)
            }
        }
        if !missingPAs.isEmpty {
            await withTaskGroup(of: (Int64, [DetailTimeRow]?).self) { group in
                let limit = 8
                var next = 0
                for _ in 0..<min(limit, missingPAs.count) {
                    let pa = missingPAs[next]
                    next += 1
                    group.addTask { (pa, await fetchDetailTimeRows(paId: pa, includeAllSellTypes: true, headers: headers)) }
                }
                while let (pa, rows) = await group.next() {
                    if let rows = rows {
                        rowsByPa[pa, default: []].append(contentsOf: rows)
                        for r in rows where r.tId != "0" { rowsByTid[r.tId] = r }
                    }
                    if next < missingPAs.count {
                        let pa2 = missingPAs[next]
                        next += 1
                        group.addTask { (pa2, await fetchDetailTimeRows(paId: pa2, includeAllSellTypes: true, headers: headers)) }
                    }
                }
            }
        }

        // 回填精确时间与库存
        for (pa, idxs) in groups {
            for i in idxs {
                let p = products[i]
                var row = rowsByTid[p.tId]
                if row == nil, let rows = rowsByPa[pa], !p.startRaw.isEmpty {
                    let minutePrefix = String(p.startRaw.prefix(16))
                    row = rows.first { $0.taskStart.hasPrefix(minutePrefix) }
                }
                guard let found = row else { continue }
                if DXConfig.hasSecondPrecision(found.taskStart), let ms = DXConfig.parseServerTime(found.taskStart) {
                    products[i].startRaw = found.taskStart
                    products[i].startAtMs = ms
                }
                if let rc = found.remainCount { products[i].remainCount = rc }
                if let tc = found.taskCount, tc >= 0 { products[i].taskCount = tc }
                if let ir = found.isRemain { products[i].isRemain = ir }
            }
        }
    }

    /// 拉取全部「即将开始」商品（关键词提醒扫描用），按 100 条一页翻完，最多 8 页。
    /// 默认不逐条补全精确时间（商品多时太慢）；命中关键词后对命中商品单独调用 enrichPreciseStart 补全到秒。
    static func fetchAllUpcoming(preciseStart: Bool = false) async throws -> [Product] {
        var all: [Product] = []
        var seen = Set<String>()
        var pageNo = 1
        while pageNo <= 8 {
            let page = try await fetchProducts(status: 2, keywords: "", pageNo: pageNo, pageSize: 100, preciseStart: preciseStart)
            for p in page.items where !seen.contains(p.tId) {
                seen.insert(p.tId)
                all.append(p)
            }
            if page.items.isEmpty || all.count >= page.total { break }
            pageNo += 1
        }
        return all
    }

    /// 判断某商品是否在该账号的可见范围内（带该账号 Cookie 调 /pa/index）：
    /// 站点带 Cookie 后只返回该账号可抢的商品，且关键词搜索同样受限，因此用商品标题搜索并核对 tId 即可。
    /// 先复验登录态：Cookie 失效时站点会退回未筛选的匿名列表，不能当成可见。
    static func checkProductVisibility(session rawSession: String, productID: String, title: String, sellType: Int) async -> DXProductVisibility {
        guard let session = DXConfig.extractSessionValue(rawSession) else { return .invalidSession }
        let state = await checkSession(session)
        if state == .invalid { return .invalidSession }
        let tid = productID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tid.isEmpty else { return .unknown }

        let titleTrim = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var keywords: [String] = []
        if !titleTrim.isEmpty {
            keywords.append(titleTrim)
            let prefix = String(titleTrim.prefix(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 2 && prefix != titleTrim { keywords.append(prefix) }
        }
        let primary = sellType == 1 ? 1 : 2
        let statuses = [primary, primary == 1 ? 2 : 1]
        var anySuccess = false

        if keywords.isEmpty {
            // 没有商品标题（例如手动只填了商品 ID）：翻该账号的可见列表逐页找，最多 15 页
            for status in statuses {
                var pageNo = 1
                while pageNo <= 15 {
                    do {
                        let page = try await fetchProducts(status: status, keywords: "", pageNo: pageNo, pageSize: 100, session: session, preciseStart: false)
                        anySuccess = true
                        if page.items.contains(where: { $0.tId == tid }) { return .visible }
                        if page.items.isEmpty || page.items.count < 100 { break }
                        pageNo += 1
                    } catch {
                        break
                    }
                }
            }
            return anySuccess ? .restricted : .unknown
        }

        for kw in keywords {
            for status in statuses {
                var pageNo = 1
                while pageNo <= 3 {
                    do {
                        let page = try await fetchProducts(status: status, keywords: kw, pageNo: pageNo, pageSize: 100, session: session, preciseStart: false)
                        anySuccess = true
                        if page.items.contains(where: { $0.tId == tid }) { return .visible }
                        if page.items.isEmpty || page.items.count < 100 || pageNo * 100 >= page.total { break }
                        pageNo += 1
                    } catch {
                        break
                    }
                }
            }
        }
        return anySuccess ? .restricted : .unknown
    }

    private static func jsonEscape(_ s: String) -> String {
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

    /// POST /pa/detail 补全剩余库存
    static func fillStock(_ product: inout Product, session: String = "") async -> Bool {
        guard product.paId > 0 else { return false }
        let body = "{\"pa_id\":\(product.paId),\"sell_type\":\(product.sellType),\"type\":\"mobile\"}"
        do {
            let cookie = session.isEmpty ? nil : DXConfig.formatCookie(session)
            let resp = try await DXNetwork.post(
                url: URL(string: DXConfig.baseURL + "/pa/detail"),
                body: body,
                headers: DXNetwork.baseHeaders(cookie: cookie).merging(["Content-Type": "application/json; charset=utf-8"]) { _, new in new },
                timeout: 8.0
            )
            let root = try parseRoot(resp.text)
            let data = root["data"] as? [[String: Any]] ?? []
            guard !data.isEmpty else { return false }
            var match: [String: Any]? = nil
            for row in data {
                let tid = String((row["t_id"] as? NSNumber)?.int64Value ?? 0)
                if tid == product.tId { match = row; break }
                let start = row["task_start"] as? String ?? ""
                if match == nil && !product.startRaw.isEmpty && start.hasPrefix(product.startRaw) {
                    match = row
                }
            }
            guard let row = match ?? data.first else { return false }
            // 详情接口的 task_start 精确到秒，列表接口只到分钟：同步修正开抢时间，避免按整分整秒定时
            let preciseStart = (row["task_start"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if DXConfig.hasSecondPrecision(preciseStart), let ms = DXConfig.parseServerTime(preciseStart) {
                product.startRaw = preciseStart
                product.startAtMs = ms
            }
            if let remain = row["remain_count"] as? NSNumber { product.remainCount = remain.intValue }
            if let tc = row["task_count"] as? NSNumber, tc.intValue >= 0 { product.taskCount = tc.intValue }
            if let ir = row["is_remain"] as? NSNumber { product.isRemain = ir.intValue >= 1 }
            return true
        } catch {
            return false
        }
    }

    // MARK: - 抢购 / 订单校验

    static func grabOnce(session: String, productID: String) async throws -> String {
        let resp = try await DXNetwork.post(
            url: DXConfig.grabURL(productID),
            body: "",
            headers: DXNetwork.baseHeaders(cookie: DXConfig.formatCookie(session)),
            timeout: DXConfig.grabTimeout
        )
        return resp.text
    }

    /// 抢购返回 success 后查询订单列表，首单有 title 才算真正抢到
    static func checkOrder(session: String) async -> (title: String, imageURL: String)? {
        do {
            let resp = try await DXNetwork.post(
                url: DXConfig.orderListURL(),
                body: DXConfig.orderListBody,
                headers: DXNetwork.baseHeaders(cookie: DXConfig.formatCookie(session))
                    .merging(["Content-Type": "application/json"]) { _, new in new },
                timeout: 4.0
            )
            guard let root = dict(resp.text),
                  let list = root["orderList"] as? [[String: Any]],
                  let first = list.first else { return nil }
            let title = (first["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let image = (first["sipping_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? nil : (title, image)
        } catch {
            return nil
        }
    }

    // MARK: - 解析辅助

    private static func dict(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func parseRoot(_ text: String) throws -> [String: Any] {
        guard let root = dict(text) else { throw DXAPIError.message("数据格式异常") }
        if let error = root["error"] as? [String: Any] {
            let errno = (error["errno"] as? NSNumber)?.intValue ?? -1
            if errno != 200 {
                let msg = (error["usermsg"] as? String) ?? ""
                throw DXAPIError.message(msg.isEmpty || msg == "success" ? "请求失败（\(errno)）" : msg)
            }
        }
        return root
    }

    private static func parseProduct(_ o: [String: Any]) -> Product? {
        let tid = String((o["t_id"] as? NSNumber)?.int64Value ?? 0)
        guard tid != "0", !tid.isEmpty else { return nil }
        let raw = (o["task_start"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Product(
            tId: tid,
            paId: (o["pa_id"] as? NSNumber)?.int64Value ?? 0,
            title: (o["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            imgUrl: (o["img"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            price: (o["price"] as? NSNumber)?.doubleValue ?? 0,
            currentPrice: (o["current_price"] as? NSNumber)?.doubleValue ?? 0,
            sellType: (o["sell_type"] as? NSNumber)?.intValue ?? 2,
            startAtMs: DXConfig.parseServerTime(raw) ?? 0,
            startRaw: raw,
            taskCount: (o["task_count"] as? NSNumber)?.intValue ?? -1,
            remainCount: -1,
            isRemain: ((o["is_remain"] as? NSNumber)?.intValue ?? 1) >= 1
        )
    }

    private static func firstNonEmpty(in obj: [String: Any], keys: [String]) -> String {
        for key in keys {
            guard let value = obj[key] as? String else { continue }
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty || v.lowercased() == "null" || DXConfig.isPhoneLike(v) { continue }
            return v
        }
        return ""
    }

    /// 与安卓一致的 usermsg 提取与停止关键词匹配（含 Unicode 转义反转义）
    static func extractUsermsg(_ body: String) -> String? {
        if let root = dict(body), let msg = root["usermsg"] as? String { return msg }
        if let match = DXConfig.firstCapture("\"usermsg\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"", in: body) {
            return unescape(match)
        }
        return nil
    }

    static func isSessionInvalid(_ body: String) -> Bool {
        guard let root = dict(body), let error = root["error"] as? [String: Any] else { return false }
        return (error["errno"] as? NSNumber)?.intValue == 431
    }

    static func isSuccess(_ body: String, usermsg: String?) -> Bool {
        (usermsg == "success") || body.contains("\"usermsg\":\"success\"")
    }

    /// 匹配「任务抢光了，下次再来吧」类提示，返回提示文案；没有则返回 nil
    static func matchSoldOut(_ body: String, usermsg: String?) -> String? {
        var texts: [String] = []
        if let u = usermsg, !u.isEmpty { texts.append(u) }
        if !body.isEmpty {
            texts.append(body)
            texts.append(unescape(body))
        }
        for kw in DXConfig.soldOutKeywords {
            if texts.contains(where: { $0.contains(kw) }) {
                if let u = usermsg, u.contains(kw), !u.isEmpty { return u }
                return kw
            }
        }
        return nil
    }

    static func matchStopKeyword(_ body: String, usermsg: String?) -> String? {
        for kw in DXConfig.stopKeywords where body.contains(kw) { return kw }
        if let usermsg = usermsg {
            for kw in DXConfig.stopKeywords where usermsg.contains(kw) { return kw }
        }
        let decoded = unescape(body)
        for kw in DXConfig.stopKeywords where decoded.contains(kw) { return kw }
        return nil
    }

    /// 处理 JSON 字符串中的 \uXXXX 等转义
    static func unescape(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                i += 2
                switch next {
                case "u":
                    if i + 4 <= chars.count,
                       let code = UInt16(String(chars[i..<(i + 4)]), radix: 16),
                       let scalar = UnicodeScalar(code) {
                        out.unicodeScalars.append(scalar)
                        i += 4
                        continue
                    }
                    out.append("\\u")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                default: out.append(next)
                }
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }
}

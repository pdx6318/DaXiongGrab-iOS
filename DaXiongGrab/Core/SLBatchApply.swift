import Foundation

/// 石榴批量试用申请
/// 支持两种模式：
/// 1) 试用专区全部商品：读取试用专区全部商品，按关键词 / 价格 / 库存 / 名额等规则过滤；
///    可立即申请的直接批量提交，今日名额已满但有库存的直接加入定时申请（时间跟随用户设定）；
/// 2) 起始 ID 扫描：从指定活动 ID 起递减 / 递增逐个检查。
/// 「已申请过」按每个账号自己的 order_trial_id 逐个校验（不是只看第一个账号）。
/// 与正常试用专区/定时申请完全隔离，日志统一写入石榴共享日志 sl_run.log。

struct SLBatchAccount: Identifiable {
    let id = UUID()
    var name: String
    var serverId: Int64
    var session: String
    var fromApp: Bool

    var label: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "ID \(serverId)" : "\(n)（\(serverId)）"
    }
}

struct SLBatchConfig {
    var startID: Int64
    var descending: Bool = true
    var count: Int = 450
    var minPrice: Double = 5
    var keywords: [String] = []
    var accounts: [SLBatchAccount] = []
    var concurrency: Int = 5
}

struct SLBatchSummary {
    var scanned: Int = 0
    var eligible: Int = 0
    var scheduled: Int = 0
    var succeeded: Int = 0
    var alreadyApplied: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
}

enum SLBatchDefaults {
    /// 默认屏蔽词：读取自用户提供的参考 JS 脚本的 keywords 数组（按不区分大小写去重，保留原有顺序）
    static let keywords: [String] = [
        "短裤", "背心", "长裤", "t恤", "病", "净版", "短袖", "脚气", "外套", "虫",
        "保健贴", "运动裤", "阴道", "训练裤", "五分裤", "竹子", "随机", "裤子", "膏", "长袖",
        "防晒衣", "蟑", "鼠", "冰丝", "鱼", "染", "药", "灰指甲", "白色", "七分裤",
        "卫衣", "卫裤", "薄款", "臭", "皮肤衣", "只拍", "庆大霉素", "粪便", "礼品", "菌",
        "片", "贴", "肥", "素", "花", "假发", "驱蚊", "90", "植物", "飞蛾",
        "鸡眼", "试用装", "盒子", "脑", "球兜", "小鸡", "香珠", "喜糖", "菜地", "巧乐",
        "餐饮口罩", "驱鸟", "母猪", "单个装", "休闲裤", "菌无敌", "飞机杯", "蛇", "螺", "蚕",
        "疯长", "西瓜", "瓜果", "块根", "积液", "空甲", "袜", "裂", "挂钩", "甲",
        "黑色", "口罩", "毛桃", "一条", "开胃", "猫", "兔子", "一米", "方管", "厚壁管",
        "鳑鲏", "太白", "腌料", "鸡粉", "除草", "工业管"
    ]

    static var keywordText: String { keywords.joined(separator: "，") }
}

/// 缓存商品条目（来自试用列表 / 0 元列表的元数据，用于初筛）
struct SLBatchCatalogItem: Sendable {
    var id: Int64 = 0
    var title: String = ""
    var uPrice: String = ""
    var state: Int = 0
    var stock: Int = 0
    var fromTrial: Bool = false
}

struct SLBatchCatalogFetch {
    var items: [SLBatchCatalogItem] = []
    var warnings: [String] = []
}

/// 过滤后可申请 / 可定时的商品
struct SLBatchEligible: Identifiable, Equatable, Sendable {
    var activityId: Int64
    var title: String
    var price: String
    var img: String = ""
    var platform: String = ""
    var id: Int64 { activityId }
    var priceText: String {
        let p = price.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? "-" : "¥\(p)"
    }
}

/// 过滤结果与跳过原因统计
struct SLBatchFilterResult {
    var total: Int = 0
    var candidates: Int = 0
    var checked: Int = 0
    var eligible: [SLBatchEligible] = []
    /// 今日名额已满但有库存，可直接加入定时申请的商品
    var midnight: [SLBatchEligible] = []
    var skipped: [String: Int] = [:]
    var failed: Int = 0
    var cancelled: Bool = false
    var warning: String = ""

    private static let order = [
        "非试用商品", "标题命中屏蔽词", "价格低于下限", "尚未开始", "无库存",
        "详情读取失败"
    ]

    var skippedDetail: String {
        var parts: [String] = []
        for key in Self.order {
            if let n = skipped[key], n > 0 { parts.append("\(key) \(n)") }
        }
        for (key, n) in skipped where n > 0 && !Self.order.contains(key) {
            parts.append("\(key) \(n)")
        }
        return parts.joined(separator: " · ")
    }

    var summaryLine: String {
        var s = "共 \(total) 件，可申请 \(eligible.count) 个"
        if !midnight.isEmpty { s += "，可定时 \(midnight.count) 个" }
        let detail = skippedDetail
        if !detail.isEmpty { s += "；跳过：\(detail)" }
        if failed > 0 && (skipped["详情读取失败"] ?? 0) == 0 { s += "；详情失败 \(failed) 个" }
        if cancelled { s += "（已停止）" }
        return s
    }
}

struct SLBatchApplyTally {
    var succeeded: Int = 0
    var alreadyApplied: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
}

/// 把 App 已登录账号、JS 风格 Cookie 数组或纯用户 ID 列表解析为批量账号
enum SLBatchAccountParser {
    /// 平台按用户 ID 即可提交，会话 Cookie 可留空；留空时生成 32 位十六进制随机 PHPSESSID
    static func dummySession() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    static func splitKeywords(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" || $0 == " " || $0 == "　" || $0 == "\n" || $0 == ";" || $0 == "；" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 支持：
    /// 1) `const accounts = [ { name: "A", PHPSESSID: "xxx", id: 86066 }, ... ]`（含 // 与 /** */ 注释）
    /// 2) JSON 数组 `[{"name":"A","PHPSESSID":"xxx","id":86066}]`
    /// 3) 每行一个 ID（如 `86066`）或 `86066,PHPSESSID` / `id=86066;PHPSESSID=xxx`
    static func parse(_ raw: String) -> [SLBatchAccount] {
        let text = stripComments(raw)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var found: [(name: String, session: String, serverId: Int64)] = []

        // 1) JSON 数组
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for o in arr {
                let name = stringOf(o["name"]) ?? stringOf(o["remark"]) ?? ""
                let session = SLConfig.normalizeSession(stringOf(o["PHPSESSID"]) ?? stringOf(o["session"]))
                let uid = int64Of(o["id"]) ?? int64Of(o["userId"]) ?? 0
                if uid > 0 { found.append((name, session, uid)) }
            }
        }

        // 2) JS 对象字面量块 { name: "...", PHPSESSID: "...", id: 123 }
        if found.isEmpty {
            for block in matches(text, pattern: "\\{[^{}]*\\}") {
                let name = firstCapture(block, pattern: "(?i)\\bname\\s*[:=]\\s*[\"']?([^\"',}\\r\\n]+)[\"']?") ?? ""
                let session = SLConfig.normalizeSession(
                    firstCapture(block, pattern: "(?i)(?:PHPSESSID|session|cookie)\\s*[:=]\\s*[\"']?([A-Za-z0-9._~%+\\-=/,]+)")
                )
                let uid = Int64(firstCapture(block, pattern: "(?i)\\bid\\s*[:=]\\s*[\"']?(\\d{2,10})[\"']?") ?? "") ?? 0
                if uid > 0 {
                    found.append((name.trimmingCharacters(in: .whitespacesAndNewlines), session, uid))
                }
            }
        }

        // 3) 逐行：ID / PHPSESSID 键值对
        if found.isEmpty {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let uid = Int64(firstCapture(line, pattern: "(?i)\\b(?:id|userId|user_id)\\s*[:=]\\s*[\"']?(\\d{2,10})[\"']?") ?? "")
                    ?? Int64(firstCapture(line, pattern: "(?<!\\d)(\\d{4,10})(?!\\d)") ?? "") ?? 0
                guard uid > 0 else { continue }
                let name = firstCapture(line, pattern: "(?i)\\bname\\s*[:=]\\s*[\"']([^\"']*)[\"']") ?? ""
                let session = SLConfig.normalizeSession(
                    firstCapture(line, pattern: "(?i)(?:PHPSESSID|session)\\s*[:=]\\s*[\"']?([A-Za-z0-9._~%+\\-=/,]+)")
                        ?? firstCapture(line, pattern: "\\b([0-9a-fA-F]{32})\\b")
                )
                found.append((name.trimmingCharacters(in: .whitespacesAndNewlines), session, uid))
            }
        }

        // 去重：同一用户 ID 只留一条，优先保留有真实会话的那条
        var byID: [Int64: SLBatchAccount] = [:]
        for item in found {
            if let exists = byID[item.serverId] {
                if exists.session.isEmpty && !item.session.isEmpty {
                    var merged = exists
                    merged.session = item.session
                    if merged.name.isEmpty { merged.name = item.name }
                    byID[item.serverId] = merged
                }
            } else {
                byID[item.serverId] = SLBatchAccount(
                    name: item.name,
                    serverId: item.serverId,
                    session: item.session.isEmpty ? dummySession() : item.session,
                    fromApp: false
                )
            }
        }
        return byID.values.sorted { $0.serverId < $1.serverId }.prefix(500).map { $0 }
    }

    private static func stripComments(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "/\\*[\\s\\S]*?\\*/", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<!:)//[^\\r\\n]*", with: "", options: .regularExpression)
        return s
    }

    private static func matches(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges > 0 else { return nil }
            return ns.substring(with: m.range(at: 0))
        }
    }

    private static func firstCapture(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func stringOf(_ v: Any?) -> String? {
        if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty || t.lowercased() == "null" ? nil : t
        }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func int64Of(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value > 0 ? n.int64Value : nil }
        if let s = v as? String, let i = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)), i > 0 { return i }
        return nil
    }
}

/// 拉取试用专区全部商品列表（用于缓存与一键过滤）
enum SLBatchCatalogFetcher {
    /// 只缓存试用专区的全部商品（不再读取 0 元抢购列表）
    static func fetchAll(session: String?, userId: Int64) async -> SLBatchCatalogFetch {
        _ = userId
        var map: [Int64: SLBatchCatalogItem] = [:]
        var warnings: [String] = []
        let pageSize = 100

        do {
            var page = 1
            while page <= 30 {
                if Task.isCancelled { break }
                let res = try await SLAPI.fetchTrialList(session: session, pageIndex: page, pageSize: pageSize)
                for p in res.items where p.id > 0 {
                    map[p.id] = SLBatchCatalogItem(id: p.id, title: p.title, uPrice: p.uPrice,
                                                   state: p.state, stock: p.stock, fromTrial: true)
                }
                if res.items.isEmpty || res.items.count < pageSize || page * pageSize >= res.total { break }
                page += 1
            }
        } catch {
            warnings.append("试用专区列表：\(error.localizedDescription)")
        }

        return SLBatchCatalogFetch(items: map.values.sorted { $0.id > $1.id }, warnings: warnings)
    }
}

/// 批量申请的检查与并发提交引擎（非 MainActor，避免阻塞界面）
enum SLBatchEngine {
    // MARK: - 起始 ID 扫描模式

    static func run(_ config: SLBatchConfig,
                    log: @escaping @MainActor (String, String) -> Void) async -> SLBatchSummary {
        var summary = SLBatchSummary()
        guard !config.accounts.isEmpty, config.count > 0, config.startID > 0 else { return summary }
        let probe = config.accounts[0]

        for index in 0..<config.count {
            if Task.isCancelled { summary.cancelled = true; break }
            let id = config.descending ? config.startID - Int64(index) : config.startID + Int64(index)
            guard id > 0 else { continue }

            let detail = await SLAPI.fetchActivityDetail(session: probe.session,
                                                         userId: probe.serverId,
                                                         activityId: id)
            summary.scanned += 1
            if Task.isCancelled { summary.cancelled = true; break }
            if !detail.ok {
                await log("批量", "ID \(id) 详情读取失败：\(detail.message.isEmpty ? "无返回数据" : detail.message)")
                continue
            }
            switch verdict(detail, keywords: config.keywords, minPrice: config.minPrice) {
            case .skip(let skip):
                await log("批量", "ID \(id) 《\(detail.title)》跳过：\(skip.detail)")
                continue
            case .midnight:
                await log("批量", "ID \(id) 《\(detail.title)》今日名额已满但有库存（需定时申请），当前不立即申请")
                continue
            case .eligible:
                break
            }

            summary.eligible += 1
            let item = SLBatchEligible(activityId: id, title: detail.title, price: detail.uPrice,
                                       img: detail.img, platform: detail.platform)
            await log("批量", "ID \(id) 《\(detail.title)》可申请（\(item.priceText)），提交 \(config.accounts.count) 个账号")
            let tally = await submit(item, accounts: config.accounts, concurrency: config.concurrency, log: log)
            summary.succeeded += tally.succeeded
            summary.alreadyApplied += tally.alreadyApplied
            summary.failed += tally.failed
            if tally.cancelled { summary.cancelled = true; break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return summary
    }

    // MARK: - 缓存全部商品：过滤 + 一键批量申请

    static func filterCatalog(items: [SLBatchCatalogItem],
                              minPrice: Double,
                              keywords: [String],
                              probeSession: String?,
                              probeUserId: Int64,
                              concurrency: Int = 6,
                              onCheck: @escaping @MainActor (Int, Int) -> Void = { _, _ in },
                              log: @escaping @MainActor (String, String) -> Void) async -> SLBatchFilterResult {
        var result = SLBatchFilterResult()
        result.total = items.count

        // 初筛：用列表元数据先排除大部分不可申请商品，减少详情请求
        var candidates: [SLBatchCatalogItem] = []
        for item in items {
            if !item.fromTrial {
                result.skipped["非试用商品", default: 0] += 1
                continue
            }
            if minPrice > 0, let price = Double(item.uPrice), price < minPrice {
                result.skipped["价格低于下限", default: 0] += 1
                continue
            }
            if item.state == 4 {
                result.skipped["尚未开始", default: 0] += 1
                continue
            }
            if item.stock <= 0 {
                result.skipped["无库存", default: 0] += 1
                continue
            }
            if matchedKeyword(item.title, keywords) != nil {
                result.skipped["标题命中屏蔽词", default: 0] += 1
                continue
            }
            candidates.append(item)
        }
        result.candidates = candidates.count
        if candidates.isEmpty {
            await onCheck(0, 0)
            return result
        }

        let perChunk = max(1, min(10, concurrency))
        var cursor = 0
        while cursor < candidates.count {
            if Task.isCancelled { result.cancelled = true; break }
            let end = min(cursor + perChunk, candidates.count)
            let slice = Array(candidates[cursor..<end])
            let checked = await withTaskGroup(of: (Int, SLBatchCatalogItem, SLActivityDetail).self) { group in
                for (offset, item) in slice.enumerated() {
                    group.addTask {
                        if Task.isCancelled {
                            var d = SLActivityDetail()
                            d.activityId = item.id
                            d.message = "已停止"
                            return (offset, item, d)
                        }
                        let d = await SLAPI.fetchActivityDetail(session: probeSession,
                                                                userId: probeUserId,
                                                                activityId: item.id)
                        return (offset, item, d)
                    }
                }
                var out: [(Int, SLBatchCatalogItem, SLActivityDetail)] = []
                for await r in group { out.append(r) }
                return out.sorted { $0.0 < $1.0 }
            }
            if Task.isCancelled { result.cancelled = true; break }

            for (_, item, detail) in checked {
                result.checked += 1
                if !detail.ok {
                    result.failed += 1
                    result.skipped["详情读取失败", default: 0] += 1
                    continue
                }
                let price = detail.uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
                let entry = SLBatchEligible(activityId: detail.activityId,
                                            title: detail.title,
                                            price: price.isEmpty ? item.uPrice : price,
                                            img: detail.img,
                                            platform: detail.platform)
                switch verdict(detail, keywords: keywords, minPrice: minPrice) {
                case .skip(let skip):
                    result.skipped[skip.category, default: 0] += 1
                case .midnight:
                    result.midnight.append(entry)
                case .eligible:
                    result.eligible.append(entry)
                }
            }
            cursor = end
            await onCheck(result.checked, candidates.count)
        }
        return result
    }

    /// 一键：读取试用专区全部商品 → 关键词 / 规则过滤 → 名额已满有库存的直接定时 → 可申请商品批量提交
    static func runCatalog(accounts: [SLBatchAccount],
                           minPrice: Double,
                           keywords: [String],
                           maxApply: Int,
                           concurrency: Int = 5,
                           onProgress: @escaping @MainActor (String) -> Void = { _ in },
                           onCatalog: @escaping @MainActor ([Int64]) -> Void = { _ in },
                           onScheduleMidnight: @escaping @MainActor ([SLBatchEligible]) async -> Int = { _ in 0 },
                           log: @escaping @MainActor (String, String) -> Void) async -> SLBatchSummary {
        var summary = SLBatchSummary()
        guard let probe = accounts.first else { return summary }

        await log("批量", "一键申请：读取试用专区全部商品…")
        await onProgress("正在刷新试用专区商品…")
        let fetch = await SLBatchCatalogFetcher.fetchAll(session: probe.session, userId: probe.serverId)
        for w in fetch.warnings { await log("批量", "⚠ \(w)") }
        if Task.isCancelled {
            summary.cancelled = true
            await log("批量", "已停止")
            return summary
        }
        let items = fetch.items
        guard !items.isEmpty else {
            await log("批量", "未读取到任何试用商品，请检查网络或账号后重试")
            return summary
        }
        await onCatalog(items.map { $0.id })
        await log("批量", "缓存试用专区全部商品 \(items.count) 件，开始按屏蔽词与规则过滤…")
        await onProgress("正在过滤 \(items.count) 件商品…")

        let filter = await filterCatalog(items: items,
                                         minPrice: minPrice,
                                         keywords: keywords,
                                         probeSession: probe.session,
                                         probeUserId: probe.serverId,
                                         concurrency: max(concurrency, 6),
                                         onCheck: { done, total in
                                             onProgress("校验详情 \(done)/\(total)…")
                                         },
                                         log: log)
        summary.scanned = filter.total
        summary.eligible = filter.eligible.count
        if filter.cancelled { summary.cancelled = true }
        await onProgress(filter.summaryLine)
        await log("批量", "过滤完成：\(filter.summaryLine)")

        // 今日名额已满但有库存 → 直接加入定时申请
        if !filter.midnight.isEmpty {
            let targetAt = SLConfig.nextHourApplyAt(nowMs: DXClock.nowServerMs(), hour: 0, minute: 0, second: 0)
            let jobs = await onScheduleMidnight(filter.midnight)
            summary.scheduled = filter.midnight.count
            await log("批量", "⏰ \(filter.midnight.count) 个商品今日名额已满但有库存，已直接加入定时申请（\(SLConfig.fullDateTime(targetAt))，\(jobs) 条账号任务）")
            for e in filter.midnight.prefix(15) {
                await log("批量", "定时 ID \(e.activityId) 《\(e.title)》 \(e.priceText)")
            }
            if filter.midnight.count > 15 {
                await log("批量", "…共 \(filter.midnight.count) 个定时申请商品（日志仅列前 15 个）")
            }
        }

        guard !filter.eligible.isEmpty else {
            if filter.midnight.isEmpty {
                await log("批量", "没有可申请商品，结束")
            } else {
                await log("批量", "当前没有可立即申请的商品，已完成的定时申请会继续等待触发")
            }
            return summary
        }
        for e in filter.eligible.prefix(30) {
            await log("批量", "可申请 ID \(e.activityId) 《\(e.title)》 \(e.priceText)")
        }
        if filter.eligible.count > 30 {
            await log("批量", "…共 \(filter.eligible.count) 个可申请商品（日志仅列前 30 个）")
        }
        let chosen = maxApply > 0 ? Array(filter.eligible.prefix(maxApply)) : filter.eligible
        if chosen.count < filter.eligible.count {
            await log("批量", "按设定最多申请 \(maxApply) 个，本次申请前 \(chosen.count) 个")
        } else {
            await log("批量", "开始申请全部 \(chosen.count) 个可申请商品，账号 \(accounts.count) 个")
        }
        for (idx, item) in chosen.enumerated() {
            if Task.isCancelled { summary.cancelled = true; break }
            await log("批量", "【\(idx + 1)/\(chosen.count)】ID \(item.activityId) 《\(item.title)》 \(item.priceText) 逐账号校验并提交 \(accounts.count) 个账号")
            let tally = await submit(item, accounts: accounts, concurrency: concurrency, log: log)
            summary.succeeded += tally.succeeded
            summary.alreadyApplied += tally.alreadyApplied
            summary.failed += tally.failed
            if tally.cancelled { summary.cancelled = true; break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return summary
    }

    // MARK: - 并发提交（逐账号校验是否已申请过）

    private enum SubmitOutcome: Sendable {
        case success(String)
        case alreadyApplied
        case failed(String)
    }

    private static func submit(_ item: SLBatchEligible,
                               accounts: [SLBatchAccount],
                               concurrency: Int,
                               log: @escaping @MainActor (String, String) -> Void) async -> SLBatchApplyTally {
        var tally = SLBatchApplyTally()
        let chunkSize = max(1, min(10, concurrency))
        var cursor = 0
        while cursor < accounts.count {
            if Task.isCancelled { tally.cancelled = true; break }
            let end = min(cursor + chunkSize, accounts.count)
            let slice = Array(accounts[cursor..<end])
            let results = await withTaskGroup(of: (String, SubmitOutcome).self) { group in
                for acc in slice {
                    group.addTask {
                        let label = "\(acc.name.isEmpty ? "ID\(acc.serverId)" : acc.name)(\(acc.serverId))"
                        // order_trial_id 按账号区分：每个账号单独查详情确认是否已申请过，避免漏掉未申请账号或重复提交已申请账号
                        let detail = await SLAPI.fetchActivityDetail(session: acc.session,
                                                                      userId: acc.serverId,
                                                                      activityId: item.activityId)
                        if detail.ok && detail.orderTrialId > 0 {
                            return (label, .alreadyApplied)
                        }
                        let r = await SLAPI.apply(session: acc.session,
                                                  accountId: acc.serverId,
                                                  activityId: item.activityId)
                        if r.outcome == .success { return (label, .success(r.msg)) }
                        return (label, .failed(r.msg))
                    }
                }
                var out: [(String, SubmitOutcome)] = []
                for await r in group { out.append(r) }
                return out
            }
            for (label, outcome) in results {
                switch outcome {
                case .success:
                    tally.succeeded += 1
                    await log("批量", "ID \(item.activityId) \(label) ✓ 申请成功")
                case .alreadyApplied:
                    tally.alreadyApplied += 1
                    await log("批量", "ID \(item.activityId) \(label) — 已申请过，跳过")
                case .failed(let msg):
                    tally.failed += 1
                    await log("批量", "ID \(item.activityId) \(label) ✗ 申请失败：\(msg.isEmpty ? "未知原因" : msg)")
                }
            }
            cursor = end
        }
        return tally
    }

    // MARK: - 申请前检查（不照搬外部脚本，独立实现）

    struct SLBatchSkip: Sendable {
        let category: String
        let detail: String
    }

    enum SLBatchVerdict: Sendable {
        case skip(SLBatchSkip)
        case eligible
        /// 今日名额已满但有库存，可加入定时申请
        case midnight
    }

    /// 标题命中的第一个屏蔽词（不区分大小写）
    static func matchedKeyword(_ title: String, _ keywords: [String]) -> String? {
        let lower = title.lowercased()
        for kw in keywords where !kw.isEmpty {
            if lower.contains(kw.lowercased()) { return kw }
        }
        return nil
    }

    /// 详情级校验：价格、是否开始、库存、屏蔽词、今日名额。
    /// 注意：order_trial_id 是「每个账号各自是否已申请」的字段，不能用一个账号的详情代表全部账号，
    /// 因此这里不做已申请判断，改在提交时对每个账号逐单独查详情校验。
    static func verdict(_ d: SLActivityDetail, keywords: [String], minPrice: Double) -> SLBatchVerdict {
        if d.title.isEmpty {
            return .skip(SLBatchSkip(category: "详情读取失败", detail: "无商品标题"))
        }
        if minPrice > 0, let price = Double(d.uPrice), price < minPrice {
            return .skip(SLBatchSkip(category: "价格低于下限", detail: "价格 ¥\(d.uPrice) 低于 ¥\(Int(minPrice))"))
        }
        if d.state == 4 {
            return .skip(SLBatchSkip(category: "尚未开始", detail: "尚未开始申请"))
        }
        if let kw = matchedKeyword(d.title, keywords) {
            return .skip(SLBatchSkip(category: "标题命中屏蔽词", detail: "标题命中屏蔽词「\(kw)」"))
        }
        if d.countStock <= 0 {
            return .skip(SLBatchSkip(category: "无库存", detail: "库存为 0"))
        }
        if d.trialRobState <= 0 {
            return .midnight
        }
        return .eligible
    }
}

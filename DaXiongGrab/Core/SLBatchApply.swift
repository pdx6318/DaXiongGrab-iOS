import Foundation

/// 隐藏功能：石榴批量试用申请（起始 ID 从「全部商品」缓存的最新 ID 推进，带标题关键词屏蔽）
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
    var succeeded: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
}

enum SLBatchDefaults {
    /// 默认屏蔽词（可在页面里自由增删；不照搬任何外部脚本，仅作常用过滤起点）
    static let keywords: [String] = [
        "短裤", "背心", "长裤", "t恤", "短袖", "卫衣", "外套", "裤子", "袜子",
        "白色", "黑色", "口罩", "药", "膏", "贴", "片", "随机", "试用装",
        "单个装", "礼品", "驱蚊", "蟑", "鼠", "鱼", "花", "肥", "臭"
    ]

    static var keywordText: String { keywords.joined(separator: "，") }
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

/// 批量申请的检查与并发提交引擎（非 MainActor，避免阻塞界面）
enum SLBatchEngine {
    static func run(_ config: SLBatchConfig,
                    log: @escaping @MainActor (String, String) -> Void) async -> SLBatchSummary {
        var summary = SLBatchSummary()
        guard !config.accounts.isEmpty, config.count > 0, config.startID > 0 else { return summary }
        let probe = config.accounts[0]
        let chunkSize = max(1, min(10, config.concurrency))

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
            if let reason = skipReason(detail, keywords: config.keywords, minPrice: config.minPrice) {
                await log("批量", "ID \(id) 《\(detail.title)》跳过：\(reason)")
                continue
            }

            summary.eligible += 1
            await log("批量", "ID \(id) 《\(detail.title)》可申请（价格 ¥\(detail.uPrice)），提交 \(config.accounts.count) 个账号")

            var cursor = 0
            while cursor < config.accounts.count {
                if Task.isCancelled { summary.cancelled = true; break }
                let end = min(cursor + chunkSize, config.accounts.count)
                let slice = Array(config.accounts[cursor..<end])
                let results = await withTaskGroup(of: (String, Bool, String).self) { group in
                    for acc in slice {
                        group.addTask {
                            let r = await SLAPI.apply(session: acc.session,
                                                      accountId: acc.serverId,
                                                      activityId: id)
                            let label = "\(acc.name.isEmpty ? "ID\(acc.serverId)" : acc.name)(\(acc.serverId))"
                            return (label, r.outcome == .success, r.msg)
                        }
                    }
                    var out: [(String, Bool, String)] = []
                    for await item in group { out.append(item) }
                    return out
                }
                for (label, ok, msg) in results {
                    if ok { summary.succeeded += 1 } else { summary.failed += 1 }
                    await log("批量", "ID \(id) \(label) \(ok ? "✓ 申请成功" : "✗ 申请失败：\(msg.isEmpty ? "未知原因" : msg)")")
                }
                cursor = end
            }
            if summary.cancelled { break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return summary
    }

    /// 独立实现的申请前检查：过滤低价、未开放、无名额、无库存、已申请与屏蔽词
    static func skipReason(_ d: SLActivityDetail, keywords: [String], minPrice: Double) -> String? {
        if d.title.isEmpty { return "无商品标题" }
        if d.state == 4 { return "尚未开始申请" }
        if minPrice > 0, let price = Double(d.uPrice), price < minPrice {
            return "价格 ¥\(d.uPrice) 低于 ¥\(Int(minPrice))"
        }
        if d.trialRobState <= 0 { return "非试用商品或今日名额已满" }
        if d.countStock <= 0 { return "库存为 0" }
        if d.orderTrialId > 0 { return "该账号已申请过" }
        let lower = d.title.lowercased()
        for kw in keywords where !kw.isEmpty {
            if lower.contains(kw.lowercased()) { return "标题命中屏蔽词「\(kw)」" }
        }
        return nil
    }
}

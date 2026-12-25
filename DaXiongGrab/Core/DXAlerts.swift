import Foundation
import SwiftUI

/// PushPlus 推送加：POST https://www.pushplus.plus/send
enum DXPushPlus {
    struct SendResult {
        let ok: Bool
        let message: String
    }

    /// 发送一条文本推送；返回是否成功与说明（code 200 为成功）
    static func send(token: String, title: String, content: String) async -> SendResult {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return SendResult(ok: false, message: "请先填写 PushPlus token") }
        guard let url = URL(string: DXConfig.pushplusSendURL) else {
            return SendResult(ok: false, message: "推送地址无效")
        }
        let payload: [String: Any] = [
            "token": t,
            "title": title,
            "content": content,
            "template": "txt"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return SendResult(ok: false, message: "推送内容编码失败")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        do {
            let (respData, _) = try await URLSession.shared.data(for: req)
            guard let root = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
                return SendResult(ok: false, message: "PushPlus 响应解析失败")
            }
            let code = (root["code"] as? NSNumber)?.intValue ?? -1
            let msg = (root["msg"] as? String) ?? ""
            if code == 200 {
                return SendResult(ok: true, message: msg.isEmpty ? "发送成功" : msg)
            }
            return SendResult(ok: false, message: msg.isEmpty ? "推送失败（code \(code)）" : "\(msg)（code \(code)）")
        } catch {
            return SendResult(ok: false, message: error.localizedDescription)
        }
    }

    /// 把命中的商品拼成推送标题与正文（extraLines 用于附加自动定时结果等说明）
    static func formatMatches(titlePrefix: String, matches: [DXAlertMatch], totalMatched: Int,
                              extraLines: [String] = []) -> (title: String, content: String) {
        let head = matches.first?.title ?? ""
        let title: String
        if matches.count <= 1 {
            title = "\(titlePrefix)｜\(head)"
        } else {
            title = "\(titlePrefix)｜\(head) 等 \(totalMatched) 个商品"
        }
        var lines: [String] = []
        let keywords = Array(Set(matches.map { $0.keyword })).sorted()
        lines.append("发现 \(totalMatched) 个标题包含关键词的商品（命中关键词：\(keywords.joined(separator: "、"))）")
        lines.append("")
        for (idx, m) in matches.enumerated() {
            lines.append("\(idx + 1). \(m.title)")
            let time = m.startAtMs > 0 ? DXConfig.formatProductStart(m.startAtMs) : "待定"
            lines.append("   开始时间：\(time)（命中：\(m.keyword)）")
        }
        if !extraLines.isEmpty {
            lines.append("")
            lines.append(contentsOf: extraLines)
        }
        lines.append("")
        lines.append("—— 来自抢购助手 · 关键词提醒（大熊 / 石榴）")
        return (title, lines.joined(separator: "\n"))
    }
}

/// 关键词提醒：每半小时（整点 / 半点）扫描一次「即将开始」商品，
/// 标题命中任一关键词时发本地通知，并通过 PushPlus 推送到微信。
/// 仅在「设置」页开启且有至少一个关键词时工作；后台依赖静音音频保活维持进程存活。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class DXKeywordAlerts {
    static let shared = DXKeywordAlerts()

    /// 正在检测中
    var checking = false
    /// 下一次计划检测的服务器时间（毫秒），0 表示未开启
    var nextCheckAt: Int64 = 0
    /// 最近一次手动检测的提示文案
    var toast: String = ""

    private var loopTask: Task<Void, Never>?

    var isEnabledAndReady: Bool {
        let s = DXStore.shared.alertSettings
        return s.enabled && !s.cleanedKeywords.isEmpty
    }

    // MARK: - 生命周期

    func bootstrap() {
        restart()
        Task { await checkIfDue() }
    }

    private var loopSignature = ""

    /// 开关 / 关键词变化后调用：重启定时循环，并立即检查是否该检测
    func restart() {
        loopTask?.cancel()
        loopTask = nil
        let s = DXStore.shared.alertSettings
        loopSignature = Self.signature(s)
        guard s.enabled && !s.cleanedKeywords.isEmpty else {
            nextCheckAt = 0
            return
        }
        if DXTunnelMode.isTakeover {
            // 隧道接管期间：主 App 只计算下次检测时间供界面显示，实际检测循环由扩展进程运行
            let now = DXClock.shared.nowServerMs()
            if s.lastCheckAt == 0 {
                nextCheckAt = Self.isWithinWindow(now, settings: s) ? now : Self.nextSlot(after: now, settings: s)
            } else {
                nextCheckAt = Self.nextSlot(after: s.lastCheckAt, settings: s)
            }
            return
        }
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    private static func signature(_ s: DXAlertSettings) -> String {
        "\(s.enabled)|\(s.cleanedKeywords.joined(separator: ","))|\(s.activeStartMinute)|\(s.activeEndMinute)|\(s.checkIntervalMin)|\(s.lastCheckAt)|\(s.pushplusToken.count)"
    }

    /// 隧道接管状态变化（主 App）：接管时停掉本地循环，解除后恢复并补一次到点检测
    func tunnelModeChanged() {
        restart()
        if !DXTunnelMode.isTakeover {
            Task { await checkIfDue() }
        }
    }

    /// 扩展进程每秒调用：设置（开关 / 关键词 / 时段 / 间隔 / 上次检测时间）变化时重启循环
    func reconcileWithStore() {
        let s = DXStore.shared.alertSettings
        let sig = Self.signature(s)
        if sig != loopSignature {
            restart()
            if !DXTunnelMode.isTakeover {
                Task { await checkIfDue() }
            }
        } else if loopTask == nil && isEnabledAndReady && !DXTunnelMode.isTakeover {
            restart()
        }
    }

    /// 回到前台 / 后台抓取时调用：跨过检测点就补一次检测（仅在设置的检测时段内）
    func checkIfDue() async {
        let s = DXStore.shared.alertSettings
        guard s.enabled, !s.cleanedKeywords.isEmpty else { return }
        let now = DXClock.shared.nowServerMs()
        guard Self.isWithinWindow(now, settings: s) else {
            nextCheckAt = Self.nextSlot(after: now, settings: s)
            return
        }
        let due: Bool
        if s.lastCheckAt == 0 {
            due = true
        } else {
            due = Self.nextSlot(after: s.lastCheckAt, settings: s) <= now
        }
        guard due else { return }
        await performCheck(manual: false)
    }

    // MARK: - 检测时段 / 间隔（北京时间）

    /// 服务器毫秒 → 北京时间当天 0 点起的分钟数
    static func minuteOfDay(_ ms: Int64) -> Int {
        let shifted = ms + 8 * 3_600_000
        let dayMs = ((shifted % 86_400_000) + 86_400_000) % 86_400_000
        return Int(dayMs / 60_000)
    }

    /// 时段长度（分钟）；开始与结束相同按全天 24 小时；结束早于开始表示跨午夜
    static func windowLengthMinutes(start: Int, end: Int) -> Int {
        if start == end { return 1440 }
        if end > start { return end - start }
        return end + 1440 - start
    }

    /// 当前时刻是否在设置的检测时段内
    static func isWithinWindow(_ ms: Int64, settings: DXAlertSettings) -> Bool {
        let s = settings.clampedStartMinute
        let e = settings.clampedEndMinute
        if s == e { return true }
        let m = minuteOfDay(ms)
        if s < e { return m >= s && m <= e }
        return m >= s || m <= e
    }

    /// 严格晚于给定时刻的下一个检测点（按检测时段起点对齐，每 N 分钟一个点）
    static func nextSlot(after ms: Int64, settings: DXAlertSettings) -> Int64 {
        let start = settings.clampedStartMinute
        let end = settings.clampedEndMinute
        let intervalMs = Int64(settings.clampedIntervalMin) * 60_000
        let lenMs = Int64(windowLengthMinutes(start: start, end: end)) * 60_000
        let startMs = Int64(start) * 60_000
        let shifted = ms + 8 * 3_600_000
        var dayIdx = shifted / 86_400_000
        if shifted < 0 && shifted % 86_400_000 != 0 { dayIdx -= 1 }
        let dayStartUtc = dayIdx * 86_400_000 - 8 * 3_600_000
        for d in -1...2 {
            let base = dayStartUtc + Int64(d) * 86_400_000 + startMs
            if base > ms { return base }
            let diff = ms - base
            if diff >= 0 && diff <= lenMs {
                let k = diff / intervalMs + 1
                let offset = k * intervalMs
                if offset <= lenMs { return base + offset }
            }
        }
        return dayStartUtc + 86_400_000 + startMs
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let s = DXStore.shared.alertSettings
            guard s.enabled, !s.cleanedKeywords.isEmpty else {
                nextCheckAt = 0
                return
            }
            let now = DXClock.shared.nowServerMs()
            var next: Int64
            if s.lastCheckAt == 0 {
                next = Self.isWithinWindow(now, settings: s) ? now : Self.nextSlot(after: now, settings: s)
            } else {
                next = Self.nextSlot(after: s.lastCheckAt, settings: s)
            }
            // 错过了多个检测点但当前不在检测时段内：等到下一次时段开始，避免时段外突然检测
            if next <= now && !Self.isWithinWindow(now, settings: s) {
                next = Self.nextSlot(after: now, settings: s)
            }
            nextCheckAt = next
            if next > now {
                // 最长睡 30 秒就重算一次，配置变化 / 时钟校准能及时生效
                let waitMs = min(next - now, 30_000)
                try? await Task.sleep(nanoseconds: UInt64(max(1, waitMs)) * 1_000_000)
                continue
            }
            await performCheck(manual: false)
            // 避免边界条件导致空转
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - 检测

    /// manual = true：无论是否提醒过都把当前命中的商品推送一次（用于「立即检测」测试）
    func performCheck(manual: Bool) async {
        let snapshot = DXStore.shared.alertSettings
        let keywords = snapshot.cleanedKeywords
        guard manual || (snapshot.enabled && !keywords.isEmpty) else { return }
        guard !keywords.isEmpty else {
            if manual { toast = "请先添加至少一个关键词" }
            return
        }
        guard !checking else { return }
        checking = true
        defer { checking = false }
        if manual { toast = "" }

        let now = DXClock.nowServerMs()
        var matches: [DXAlertMatch] = []
        var present = Set<String>()
        var summaryParts: [String] = []
        var dxFailed = false

        do {
            // 先不补全精确时间（列表接口只有分钟，全量逐条查详情太慢）；命中关键词后再对命中商品补全到秒
            let all = try await DXAPI.fetchAllUpcoming(preciseStart: false)
            let upcoming = all.filter { $0.startAtMs == 0 || $0.startAtMs > now - 60_000 }
            var hitProducts: [Product] = []
            for p in upcoming {
                present.insert(p.tId)
                let lower = p.title.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    matches.append(DXAlertMatch(tId: p.tId, title: p.title, startAtMs: p.startAtMs, keyword: kw, module: "dx"))
                    hitProducts.append(p)
                }
            }
            // 命中商品逐个调用 /pa/detail 补全精确到秒的开抢时间（站点页面要求的时间精确到秒）
            if !hitProducts.isEmpty {
                var precise = hitProducts
                await DXAPI.enrichPreciseStart(&precise)
                let preciseMap = Dictionary(precise.map { ($0.tId, $0.startAtMs) }, uniquingKeysWith: { a, _ in a })
                var fixed = 0
                for i in matches.indices where matches[i].module != "sl" {
                    if let ms = preciseMap[matches[i].tId], ms > 0 {
                        if matches[i].startAtMs != ms {
                            matches[i].startAtMs = ms
                            fixed += 1
                        }
                    }
                }
                if fixed > 0 {
                    DXStore.shared.logSystem("提醒", "已补全 \(hitProducts.count) 个命中商品的精确开抢时间（精确到秒，修正 \(fixed) 个）")
                }
            }
            summaryParts.append("大熊即将开始 \(upcoming.count) 个")
        } catch {
            dxFailed = true
            summaryParts.append("大熊检测失败（\(error.localizedDescription)）")
        }

        // 石榴模块：与设置里的关键词 / PushPlus 配置共用
        let sl = await scanShiLiu(keywords: keywords, now: now)
        matches.append(contentsOf: sl.matches)
        present.formUnion(sl.present)
        summaryParts.append(sl.ok ? "石榴命中 \(sl.matches.count) 个（扫描正常）" : "石榴检测失败")

        if dxFailed && !sl.ok {
            let msg = summaryParts.joined(separator: " · ")
            var st = DXStore.shared.alertSettings
            st.lastCheckAt = now
            st.lastCheckSummary = "检测失败：\(msg)"
            DXStore.shared.alertSettings = st
            DXStore.shared.save()
            // 立即检测后同样重置下次检测时间（从本次检测时刻重新计时）
            nextCheckAt = Self.nextSlot(after: now, settings: st)
            DXStore.shared.logSystem("提醒", "关键词检测失败：\(msg)")
            if manual { toast = "检测失败：\(msg)" }
            return
        }

        matches.sort { lhs, rhs in
            let l = lhs.startAtMs == 0 ? Int64.max : lhs.startAtMs
            let r = rhs.startAtMs == 0 ? Int64.max : rhs.startAtMs
            if l != r { return l < r }
            return lhs.tId < rhs.tId
        }

        var st = DXStore.shared.alertSettings
        let notified = Set(st.notifiedIds)
        let fresh = matches.filter { !notified.contains($0.tId) }
        let toSend = manual ? matches : fresh
        let merged = Set(st.notifiedIds).union(toSend.map { $0.tId }).intersection(present)
        st.notifiedIds = Array(merged).sorted()
        st.lastCheckAt = now
        st.lastMatches = Array(matches.prefix(30))
        st.lastCheckSummary = "\(summaryParts.joined(separator: " · ")) · 命中 \(matches.count) 个 · 新 \(fresh.count) 个"
        DXStore.shared.logSystem("提醒", "关键词\(manual ? "手动检测" : "定时检测")：\(st.lastCheckSummary)")

        // 命中关键词后自动定时抢购（大熊 / 石榴，按设置里勾选的参与账号）
        var autoLines: [String] = []
        if st.autoScheduleEnabled && !matches.isEmpty {
            let handled = Set(st.autoHandledIds)
            let pendingAuto = matches.filter { !handled.contains($0.tId) }
            if pendingAuto.isEmpty {
                DXStore.shared.logSystem("提醒", "自动定时：本轮命中商品此前都已处理过，无需重复定时")
            } else if st.autoDXAccountIDs.isEmpty && st.autoSLAccountIDs.isEmpty {
                DXStore.shared.logSystem("提醒", "自动定时已开启，但尚未选择参与账号，已跳过（请到设置勾选大熊 / 石榴账号）")
            } else {
                let auto = await runAutoSchedule(candidates: pendingAuto,
                                                 zeroMap: sl.zeros, trialMap: sl.trials, now: now)
                autoLines = auto.lines
                if !auto.handledIds.isEmpty {
                    var all = Set(st.autoHandledIds)
                    all.formUnion(auto.handledIds)
                    let sorted = all.sorted()
                    st.autoHandledIds = sorted.count > 600 ? Array(sorted.suffix(600)) : sorted
                }
            }
        }
        DXStore.shared.alertSettings = st
        DXStore.shared.save()
        // 立即检测 / 定时检测完成后：从本次检测时刻重新计算下次检测时间并立即刷新显示
        nextCheckAt = Self.nextSlot(after: now, settings: st)

        let hadError = dxFailed || !sl.ok
        let autoTail = autoLines.isEmpty ? "" : "，已自动定时 \(autoLines.count) 项"
        // 有新的自动定时结果但商品此前已提醒过时，也补发一次通知/微信推送，确保自动定时结果能到微信
        let notifyList = (toSend.isEmpty && !autoLines.isEmpty) ? Array(matches.prefix(30)) : toSend
        if !notifyList.isEmpty {
            DXNotifications.shared.notifyKeywordMatches(notifyList, totalMatched: matches.count,
                                                        keywords: keywords, autoLines: autoLines)
            let token = st.pushplusToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                var extra: [String] = []
                if !autoLines.isEmpty {
                    extra.append("🤖 已自动定时抢购：")
                    for line in autoLines { extra.append("• \(line)") }
                }
                let text = DXPushPlus.formatMatches(titlePrefix: "关键词提醒", matches: notifyList,
                                                    totalMatched: matches.count, extraLines: extra)
                let res = await DXPushPlus.send(token: token, title: text.title, content: text.content)
                var latest = DXStore.shared.alertSettings
                latest.lastPushAt = DXClock.nowServerMs()
                latest.lastPushResult = res.ok ? "推送成功：\(res.message)" : "推送失败：\(res.message)"
                DXStore.shared.alertSettings = latest
                DXStore.shared.save()
                DXStore.shared.logSystem("提醒", "PushPlus \(res.ok ? "推送成功" : "推送失败")：\(res.message)（\(notifyList.count) 个商品\(autoTail)）")
                if manual {
                    toast = (res.ok ? "命中 \(matches.count) 个商品，已发通知并推送微信\(autoTail)" : "命中 \(matches.count) 个商品，本地通知已发，但 PushPlus 推送失败：\(res.message)\(autoTail)")
                }
            } else if manual {
                toast = "命中 \(matches.count) 个商品，已发本地通知（未配置 PushPlus，未推送微信）\(autoTail)"
            }
        } else if manual {
            if matches.isEmpty {
                toast = hadError ? "检测完成但部分模块失败：\(summaryParts.joined(separator: " · "))" : "未发现包含关键词的商品"
            } else {
                toast = "命中的 \(matches.count) 个商品此前已提醒过，暂无新增"
            }
        }
    }

    // MARK: - 命中后自动定时

    private struct SLKeywordScan {
        var matches: [DXAlertMatch] = []
        var present: Set<String> = []
        var zeros: [String: SLZeroProduct] = [:]
        var trials: [String: SLTrialProduct] = [:]
        var ok: Bool = false
    }

    /// 对尚未处理过的命中商品，按设置里选择的大熊 / 石榴账号自动定时抢购。
    /// 返回展示/推送用文案与已处理商品 tId（避免每半小时重复定时）。
    private func runAutoSchedule(candidates: [DXAlertMatch],
                                 zeroMap: [String: SLZeroProduct],
                                 trialMap: [String: SLTrialProduct],
                                 now: Int64) async -> (lines: [String], handledIds: [String]) {
        let settings = DXStore.shared.alertSettings
        let dxStore = DXStore.shared
        let slStore = SLStore.shared
        var lines: [String] = []
        var handled: [String] = []

        // 大熊：关键词命中的商品优先定时，按开抢时间排序，不占每账号 2 个手动定时上限；
        // 每个勾选的账号先用 Cookie 检测是否能抢，只自动定时可抢的前 3 个。
        let dxMatches = candidates.filter { !$0.isShiLiu }
            .sorted { lhs, rhs in
                let l = lhs.startAtMs == 0 ? Int64.max : lhs.startAtMs
                let r = rhs.startAtMs == 0 ? Int64.max : rhs.startAtMs
                if l != r { return l < r }
                return lhs.tId < rhs.tId
            }
        if !dxMatches.isEmpty {
            let dxIDs = settings.autoDXIDs
            let dxAccounts = dxStore.accounts.filter {
                dxIDs.contains($0.id) && $0.hasSession && !$0.state.isActive
                    && dxStore.grabLimit(accountID: $0.id) == nil
            }
            if dxAccounts.isEmpty {
                dxStore.logSystem("提醒", "自动定时：大熊命中 \(dxMatches.count) 个商品，但没有可用的大熊账号（未勾选 / 未登录 / 任务中 / 抢购受限），已跳过")
            } else {
                let maxPerAccount = 3
                var scheduledCount: [UUID: Int] = [:]
                for acc in dxAccounts { scheduledCount[acc.id] = 0 }
                for (idx, m) in dxMatches.enumerated() {
                    guard m.startAtMs > 0 else {
                        handled.append(m.tId)
                        dxStore.logSystem("提醒", "自动定时跳过：大熊「\(m.title)」缺少开抢时间")
                        continue
                    }
                    guard m.startAtMs - DXConfig.earlyMs > now + 200 else {
                        handled.append(m.tId)
                        dxStore.logSystem("提醒", "自动定时跳过：大熊「\(m.title)」已到点或即将开抢")
                        continue
                    }
                    // 仅保留还没排满前 3 个、且当前仍可用的大熊账号
                    let activeAccounts = dxAccounts.filter { acc in
                        guard (scheduledCount[acc.id] ?? 0) < maxPerAccount else { return false }
                        guard let latest = dxStore.account(acc.id) else { return false }
                        return latest.hasSession && !latest.state.isActive
                            && dxStore.grabLimit(accountID: acc.id) == nil
                    }
                    if activeAccounts.isEmpty {
                        let rest = dxMatches[idx...].map { $0.tId }
                        handled.append(contentsOf: rest)
                        dxStore.logSystem("提醒", "自动定时：大熊各账号已完成可抢前 \(maxPerAccount) 个自动定时，本轮其余 \(rest.count) 个命中商品不再处理")
                        break
                    }
                    handled.append(m.tId)
                    let product = Product(tId: m.tId, paId: 0, title: m.title, imgUrl: "",
                                          price: 0, currentPrice: 0, sellType: 2,
                                          startAtMs: m.startAtMs, startRaw: "",
                                          taskCount: -1, remainCount: -1, isRemain: true)
                    // 并发用各账号 Cookie 校验该商品对账号是否可见（站点受限账号看不到也抢不了）
                    var visByID: [UUID: DXProductVisibility] = [:]
                    await withTaskGroup(of: (UUID, DXProductVisibility).self) { group in
                        for acc in activeAccounts {
                            let session = acc.session
                            let pid = m.tId
                            let title = m.title
                            group.addTask {
                                let vis = await DXAPI.checkProductVisibility(session: session, productID: pid,
                                                                             title: title, sellType: 2)
                                return (acc.id, vis)
                            }
                        }
                        for await (aid, vis) in group { visByID[aid] = vis }
                    }
                    var scheduledNames: [String] = []
                    var skipped: [String] = []
                    for acc in activeAccounts {
                        let name = dxStore.displayName(acc)
                        switch visByID[acc.id] ?? .unknown {
                        case .visible:
                            guard let latest = dxStore.account(acc.id), latest.hasSession,
                                  !latest.state.isActive, dxStore.grabLimit(accountID: acc.id) == nil else { continue }
                            let target = m.startAtMs - DXConfig.earlyMs
                            let existingJobs = DXStore.shared.jobs(for: acc.id)
                            // 已有同商品同时间的定时（手动或之前已自动定时）：跳过关键词定时，避免重复抢
                            if existingJobs.contains(where: { $0.productID == product.tId && ($0.startServerAt == m.startAtMs || $0.targetServerAt == target) }) {
                                let msg = "自动定时跳过：大熊「\(m.title)」\(name)已有同商品同时间定时"
                                skipped.append("\(name)已有同商品同时间定时，跳过")
                                dxStore.logSystem("提醒", msg)
                                continue
                            }
                            if existingJobs.contains(where: { $0.targetServerAt == target }) {
                                skipped.append("\(name)该时间已有其它定时，跳过")
                                dxStore.logSystem("提醒", "自动定时跳过：大熊「\(m.title)」\(name)在 \(DXConfig.formatClock(target)) 已有其它定时")
                                continue
                            }
                            // 关键词命中 → 优先定时（priority: true，不占 2 个手动定时上限）
                            if DXScheduler.shared.schedule(accountID: acc.id, product: product, priority: true) {
                                let n = (scheduledCount[acc.id] ?? 0) + 1
                                scheduledCount[acc.id] = n
                                scheduledNames.append("\(name)(\(n)/\(maxPerAccount))")
                            }
                        case .restricted:
                            skipped.append("\(name)看不到该商品（账号受限）")
                        case .invalidSession:
                            skipped.append("\(name)登录已过期")
                        case .unknown:
                            skipped.append("\(name)检测失败")
                        }
                    }
                    if !scheduledNames.isEmpty {
                        let line = "大熊「\(m.title)」\(DXConfig.formatProductStart(m.startAtMs)) 开抢：\(scheduledNames.joined(separator: "、"))"
                        lines.append(line)
                        dxStore.logSystem("提醒", "🤖 自动定时成功（关键词优先）：\(line)")
                    }
                    if !skipped.isEmpty && scheduledNames.isEmpty {
                        dxStore.logSystem("提醒", "自动定时未参与：大熊「\(m.title)」— \(skipped.joined(separator: "；"))")
                    } else if scheduledNames.isEmpty {
                        dxStore.logSystem("提醒", "自动定时未成功：大熊「\(m.title)」没有可用账号")
                    }
                }
            }
        }

        // 石榴：0 元抢购（按整点偏移预约下一波）/ 试用（state=4 即将开始按开放时间定时）
        let zeroMatches = candidates.filter { $0.tId.hasPrefix("sl:zero:") }
        let trialMatches = candidates.filter { $0.tId.hasPrefix("sl:trial:") }
        if !zeroMatches.isEmpty || !trialMatches.isEmpty {
            let slIDs = settings.autoSLIDs
            let slAccounts = slStore.accounts.filter { slIDs.contains($0.id) && $0.isReady }
            if slAccounts.isEmpty {
                dxStore.logSystem("提醒", "自动定时：石榴命中 \(zeroMatches.count + trialMatches.count) 个商品，但没有可用的石榴账号（未勾选 / 未就绪），已跳过")
            } else {
                // 石榴自动定时最多取前 3 个就绪账号，账号过多同时开抢会卡顿
                let picked = Array(slAccounts.prefix(3))
                let ids = picked.map { $0.id }
                let names = picked.map { slStore.displayName($0) }.joined(separator: "、")
                if slAccounts.count > 3 {
                    dxStore.logSystem("提醒", "自动定时：石榴最多取前 3 个账号开抢（已勾选 \(slAccounts.count) 个，本次使用：\(names)）")
                }
                let probe = picked.first

                for m in zeroMatches {
                    guard let p = zeroMap[m.tId] else { continue }
                    handled.append(m.tId)
                    let d = await SLAPI.fetchActivityDetail(session: probe?.session, userId: probe?.serverId ?? 0,
                                                            activityId: p.id)
                    guard d.ok else {
                        dxStore.logSystem("提醒", "自动定时失败：石榴0元「\(p.displayTitle)」详情获取失败（\(d.message)）")
                        continue
                    }
                    if d.state == 7 || d.state == 8 {
                        dxStore.logSystem("提醒", "自动定时跳过：石榴0元「\(p.displayTitle)」已结束")
                        continue
                    }
                    guard d.countDown > 0 else {
                        dxStore.logSystem("提醒", "自动定时跳过：石榴0元「\(p.displayTitle)」当前没有下一波倒计时（可能已开抢，请手动查看）")
                        continue
                    }
                    if let msg = SLScheduler.shared.reserveGrab(product: p, detail: d,
                                                                offsetSec: slStore.grabOffsetSec, accountIDs: ids) {
                        let target = SLConfig.computeTarget(detail: d, offsetSec: slStore.grabOffsetSec, fallbackNow: now)
                        let line = "石榴0元「\(p.displayTitle)」\(SLConfig.fullDateTime(target)) 发起：\(names)"
                        lines.append(line)
                        dxStore.logSystem("提醒", "🤖 自动定时成功：\(line)（\(msg)）")
                    } else {
                        dxStore.logSystem("提醒", "自动定时失败：石榴0元「\(p.displayTitle)」预约未成功（时间已过或无可用账号）")
                    }
                }

                for m in trialMatches {
                    guard let p = trialMap[m.tId], p.state == 4 else { continue }
                    handled.append(m.tId)
                    let target = await SLScheduler.shared.upcomingScheduleAt(for: p)
                    guard target > 0 else {
                        dxStore.logSystem("提醒", "自动定时失败：石榴试用「\(p.displayTitle)」无法计算开放时间")
                        continue
                    }
                    let count = SLScheduler.shared.scheduleTrialUpcoming(product: p, targetAt: target, accountIDs: ids)
                    if count > 0 {
                        let line = "石榴试用「\(p.displayTitle)」\(SLConfig.fullDateTime(target)) 自动申请：\(names)"
                        lines.append(line)
                        dxStore.logSystem("提醒", "🤖 自动定时成功：\(line)")
                    } else {
                        dxStore.logSystem("提醒", "自动定时失败：石榴试用「\(p.displayTitle)」没有可用账号")
                    }
                }
            }
        }
        return (lines, handled)
    }

    /// 扫描石榴模块：0 元抢购（有库存 / 即将上线 / 即将开抢 / 还有机会）与试用（state=4 即将开始）
    private func scanShiLiu(keywords: [String], now: Int64) async -> SLKeywordScan {
        let store = SLStore.shared
        let acc = store.accounts.first(where: { $0.hasSession })
        let session = acc?.session
        let uid = acc?.serverId ?? 0
        var scan = SLKeywordScan()

        // 0元抢购
        var page = 1
        while page <= 8 {
            guard let res = try? await SLAPI.fetchZeroList(session: session, userId: uid, pageIndex: page, pageSize: 100, states: nil) else { break }
            scan.ok = true
            for p in res.items {
                guard p.state != 7 && p.state != 8 else { continue }
                let nextAt = store.nextAt(of: p.id, now: now)
                let active = (p.state == 5 && p.stock > 0) || p.state == 4 || p.state == 6 || nextAt > 0
                guard active else { continue }
                let tId = "sl:zero:\(p.id)"
                scan.present.insert(tId)
                scan.zeros[tId] = p
                let lower = p.displayTitle.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    scan.matches.append(DXAlertMatch(tId: tId, title: "[石榴0元] \(p.displayTitle)",
                                                     startAtMs: nextAt, keyword: kw, module: "sl"))
                }
            }
            if res.items.count < 100 || page * 100 >= res.total { break }
            page += 1
        }

        // 试用（state=4 即将开始）
        page = 1
        while page <= 8 {
            guard let res = try? await SLAPI.fetchTrialList(session: session, pageIndex: page, pageSize: 100) else { break }
            scan.ok = true
            for p in res.items {
                guard p.state == 4 else { continue }
                let tId = "sl:trial:\(p.id)"
                scan.present.insert(tId)
                scan.trials[tId] = p
                let lower = p.displayTitle.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    scan.matches.append(DXAlertMatch(tId: tId, title: "[石榴试用] \(p.displayTitle)",
                                                     startAtMs: 0, keyword: kw, module: "sl"))
                }
            }
            if res.items.count < 100 || page * 100 >= res.total { break }
            page += 1
        }
        return scan
    }
}

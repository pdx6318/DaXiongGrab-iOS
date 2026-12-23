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

    /// 把命中的商品拼成推送标题与正文
    static func formatMatches(titlePrefix: String, matches: [DXAlertMatch], totalMatched: Int) -> (title: String, content: String) {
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
        lines.append("")
        lines.append("—— 来自抢购助手 · 关键词提醒（大熊 / 石榴）")
        return (title, lines.joined(separator: "\n"))
    }
}

/// 关键词提醒：每半小时（整点 / 半点）扫描一次「即将开始」商品，
/// 标题命中任一关键词时发本地通知，并通过 PushPlus 推送到微信。
/// 仅在「设置」页开启且有至少一个关键词时工作；后台依赖静音音频保活维持进程存活。
@MainActor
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

    /// 开关 / 关键词变化后调用：重启定时循环，并立即检查是否该检测
    func restart() {
        loopTask?.cancel()
        loopTask = nil
        guard isEnabledAndReady else {
            nextCheckAt = 0
            return
        }
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    /// 回到前台 / 后台抓取时调用：跨过了检测点或距上次超过半小时就补一次检测
    func checkIfDue() async {
        let s = DXStore.shared.alertSettings
        guard s.enabled, !s.cleanedKeywords.isEmpty else { return }
        let now = DXClock.shared.nowServerMs()
        let due = s.lastCheckAt == 0
            || now - s.lastCheckAt >= DXConfig.alertIntervalMs
            || Self.nextBoundary(after: s.lastCheckAt) <= now
        guard due else { return }
        await performCheck(manual: false)
    }

    /// 下一个半小时边界（服务器时钟整点 / 半点，epoch 毫秒）
    static func nextBoundary(after ms: Int64) -> Int64 {
        let interval = DXConfig.alertIntervalMs
        let rem = ms % interval
        if rem < 0 { return ms + (interval + rem) }
        let delta = rem == 0 ? interval : interval - rem
        return ms + delta
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let s = DXStore.shared.alertSettings
            guard s.enabled, !s.cleanedKeywords.isEmpty else {
                nextCheckAt = 0
                return
            }
            let now = DXClock.shared.nowServerMs()
            let next: Int64
            if s.lastCheckAt == 0 || now - s.lastCheckAt >= DXConfig.alertIntervalMs {
                next = now
            } else {
                next = Self.nextBoundary(after: s.lastCheckAt)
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
            let all = try await DXAPI.fetchAllUpcoming()
            let upcoming = all.filter { $0.startAtMs == 0 || $0.startAtMs > now - 60_000 }
            for p in upcoming {
                present.insert(p.tId)
                let lower = p.title.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    matches.append(DXAlertMatch(tId: p.tId, title: p.title, startAtMs: p.startAtMs, keyword: kw, module: "dx"))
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
            DXStore.shared.log("提醒", "\(DXClock.shared.stamp()) 关键词检测失败：\(msg)")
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
        DXStore.shared.alertSettings = st
        DXStore.shared.save()
        DXStore.shared.log("提醒", "\(DXClock.shared.stamp()) 关键词\(manual ? "手动检测" : "定时检测")：\(st.lastCheckSummary)")

        let hadError = dxFailed || !sl.ok
        if !toSend.isEmpty {
            DXNotifications.shared.notifyKeywordMatches(toSend, totalMatched: matches.count, keywords: keywords)
            let token = st.pushplusToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                let text = DXPushPlus.formatMatches(titlePrefix: "关键词提醒", matches: toSend, totalMatched: matches.count)
                let res = await DXPushPlus.send(token: token, title: text.title, content: text.content)
                var latest = DXStore.shared.alertSettings
                latest.lastPushAt = DXClock.shared.nowServerMs()
                latest.lastPushResult = res.ok ? "推送成功：\(res.message)" : "推送失败：\(res.message)"
                DXStore.shared.alertSettings = latest
                DXStore.shared.save()
                DXStore.shared.log("提醒", "PushPlus \(res.ok ? "推送成功" : "推送失败")：\(res.message)（\(toSend.count) 个商品）")
                if manual {
                    toast = (res.ok ? "命中 \(matches.count) 个商品，已发通知并推送微信" : "命中 \(matches.count) 个商品，本地通知已发，但 PushPlus 推送失败：\(res.message)")
                }
            } else if manual {
                toast = "命中 \(matches.count) 个商品，已发本地通知（未配置 PushPlus，未推送微信）"
            }
        } else if manual {
            if matches.isEmpty {
                toast = hadError ? "检测完成但部分模块失败：\(summaryParts.joined(separator: " · "))" : "未发现包含关键词的商品"
            } else {
                toast = "命中的 \(matches.count) 个商品此前已提醒过，暂无新增"
            }
        }
    }

    /// 扫描石榴模块：0 元抢购（有库存 / 即将上线 / 即将开抢 / 还有机会）与试用（state=4 即将开始）
    private func scanShiLiu(keywords: [String], now: Int64) async -> (matches: [DXAlertMatch], present: Set<String>, ok: Bool) {
        let store = SLStore.shared
        let acc = store.accounts.first(where: { $0.hasSession })
        let session = acc?.session
        let uid = acc?.serverId ?? 0
        var matches: [DXAlertMatch] = []
        var present = Set<String>()
        var ok = false

        // 0元抢购
        var page = 1
        while page <= 8 {
            guard let res = try? await SLAPI.fetchZeroList(session: session, userId: uid, pageIndex: page, pageSize: 100, states: nil) else { break }
            ok = true
            for p in res.items {
                guard p.state != 7 && p.state != 8 else { continue }
                let nextAt = store.nextAt(of: p.id, now: now)
                let active = (p.state == 5 && p.stock > 0) || p.state == 4 || p.state == 6 || nextAt > 0
                guard active else { continue }
                let tId = "sl:zero:\(p.id)"
                present.insert(tId)
                let lower = p.displayTitle.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    matches.append(DXAlertMatch(tId: tId, title: "[石榴0元] \(p.displayTitle)",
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
            ok = true
            for p in res.items {
                guard p.state == 4 else { continue }
                let tId = "sl:trial:\(p.id)"
                present.insert(tId)
                let lower = p.displayTitle.lowercased()
                if let kw = keywords.first(where: { lower.contains($0.lowercased()) }) {
                    matches.append(DXAlertMatch(tId: tId, title: "[石榴试用] \(p.displayTitle)",
                                                startAtMs: 0, keyword: kw, module: "sl"))
                }
            }
            if res.items.count < 100 || page * 100 >= res.total { break }
            page += 1
        }
        return (matches, present, ok)
    }
}

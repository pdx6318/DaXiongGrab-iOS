import SwiftUI

private struct SLTrialHit: Identifiable {
    let product: SLTrialProduct
    let score: Int
    var id: Int64 { product.id }
}

private struct SLZeroHit: Identifiable {
    let product: SLZeroProduct
    let score: Int
    var id: Int64 { product.id }
}

/// 石榴全站搜索：一次拉取全部试用 + 全部 0 元抢购商品，本地按标题 / 平台过滤并评分排序，可直接申请 / 定时 / 抢购
struct SLSearchView: View {
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared

    @State private var query = ""
    @State private var allTrials: [SLTrialProduct] = []
    @State private var allZeros: [SLZeroProduct] = []
    @State private var loading = false
    @State private var progressText = ""
    @State private var loadError = ""
    @State private var loadedAt = ""
    @State private var busyTrialIDs: Set<Int64> = []
    @State private var trialSummaries: [Int64: SLApplySummary] = [:]
    @State private var detailSummary: SLSummaryBox?
    @State private var detailProduct: SLZeroProduct?
    @State private var toast = ""
    @State private var toastTask: Task<Void, Never>?

    private var tokens: [String] {
        query.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "　" || $0 == "," || $0 == "，" })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                searchBar
                statusLine

                if trimmedQuery.isEmpty {
                    hintCard
                } else if loading && allTrials.isEmpty && allZeros.isEmpty {
                    loadingCard
                } else {
                    let tHits = trialHits
                    let zHits = zeroHits
                    if tHits.isEmpty && zHits.isEmpty {
                        Text(loading ? "正在加载全部商品，请稍候…" : "未找到标题或平台包含「\(trimmedQuery)」的商品")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textHint)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                            .dxCard()
                    } else {
                        resultCountLine(trialCount: tHits.count, zeroCount: zHits.count)
                        if !tHits.isEmpty {
                            sectionHeader("试用申请", count: tHits.count, color: "info")
                            ForEach(tHits) { hit in
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    trialHitRow(hit.product)
                                }
                            }
                        }
                        if !zHits.isEmpty {
                            sectionHeader("0元抢购", count: zHits.count, color: "success")
                            ForEach(zHits) { hit in
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    zeroHitRow(hit.product)
                                }
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .background(AppTheme.bg)
        .navigationTitle("搜索石榴商品")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新") { Task { await loadAll() } }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .disabled(loading)
            }
        }
        .task {
            if allTrials.isEmpty && allZeros.isEmpty && !loading { await loadAll() }
        }
        .sheet(item: $detailSummary) { box in
            SLApplySummarySheet(box: box)
        }
        .sheet(item: $detailProduct) { p in
            SLZeroDetailSheet(product: p)
        }
        .overlay(alignment: .bottom) {
            if !toast.isEmpty {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.82))
                    .clipShape(Capsule())
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - 顶部

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.textHint)
            TextField("输入商品名称或平台关键词，空格分词", text: $query)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(AppTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.textHint)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .background(AppTheme.inputBG)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).stroke(AppTheme.inputStroke, lineWidth: 1)
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            if loading {
                ProgressView().scaleEffect(0.7).tint(AppTheme.brand)
                Text(progressText.isEmpty ? "正在加载全部商品…" : progressText)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            } else if !loadError.isEmpty {
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
                    .lineLimit(2)
            } else {
                Text("试用 \(allTrials.count) 件 · 0元抢购 \(allZeros.count) 件" + (loadedAt.isEmpty ? "" : " · 更新于 \(loadedAt)"))
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var hintCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass.circle.fill")
                    .foregroundStyle(AppTheme.brand)
                Text("搜索全部试用与 0 元抢购商品")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Text("输入商品名称或平台关键词（多个关键词用空格隔开，需同时命中）。搜索范围包含进行中与即将开始的全部商品，可直接「一键申请」「加入定时」「立即抢购」或「定时抢购」。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var loadingCard: some View {
        HStack(spacing: 8) {
            ProgressView().tint(AppTheme.brand)
            Text(progressText.isEmpty ? "正在加载全部商品…" : progressText)
                .font(.subheadline)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .dxCard()
    }

    private func resultCountLine(trialCount: Int, zeroCount: Int) -> some View {
        Text("找到 \(trialCount + zeroCount) 件（试用 \(trialCount) · 0元抢购 \(zeroCount)）")
            .font(.caption.weight(.medium))
            .foregroundStyle(AppTheme.brand)
    }

    private func sectionHeader(_ title: String, count: Int, color: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2)
                .fill(AppTheme.state(color))
                .frame(width: 3, height: 14)
            Text("\(title)（\(count)）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
            Spacer()
        }
        .padding(.top, 2)
    }

    // MARK: - 试用行

    @ViewBuilder
    private func trialHitRow(_ p: SLTrialProduct) -> some View {
        let now = DXClock.nowServerMs()
        let job = store.trialJob(p.id)
        let busy = busyTrialIDs.contains(p.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                SLImageView(url: p.imageURL)
                    .frame(width: 62, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(p.displayTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if !p.platform.isEmpty {
                            Text(p.platform)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AppTheme.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(AppTheme.secondaryButtonBG)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text("¥\(p.priceText)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.brand)
                    }
                    trialStatus(p, job: job, now: now)
                }
                Spacer(minLength: 2)
                if busy {
                    ProgressView().tint(AppTheme.brand).frame(width: 58, height: 34)
                } else if p.state == 7 || p.state == 8 {
                    Text("已结束")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AppTheme.textHint)
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(AppTheme.secondaryButtonBG)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                } else if let j = job, j.targetAt > now {
                    Button("已定时") {
                        showToast("将于 \(SLConfig.fullDateTime(j.targetAt)) 自动申请")
                    }
                    .buttonStyle(DXOutlineButton(compact: true))
                } else if p.state == 4 {
                    Button("加入定时") { Task { await joinUpcoming(p) } }
                        .buttonStyle(DXPrimaryButton(compact: true))
                } else {
                    Button("一键申请") { Task { await applyTrial(p) } }
                        .buttonStyle(DXPrimaryButton(compact: true))
                }
            }
            if let sum = trialSummaries[p.id] {
                HStack(spacing: 6) {
                    Text("成功 \(sum.success) · 定时 \(sum.scheduled) · 失败 \(sum.failed)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(sum.success > 0 ? AppTheme.state("success") : AppTheme.textSecondary)
                    Spacer()
                    Button("详情 ›") {
                        detailSummary = SLSummaryBox(title: p.displayTitle, summary: sum)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func trialStatus(_ p: SLTrialProduct, job: SLTrialJob?, now: Int64) -> some View {
        if p.state == 7 || p.state == 8 {
            Text("已结束")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
        } else if let j = job {
            if j.targetAt > now {
                Text("⏰ 已定时 · 还有 \(SLConfig.countdown(j.targetAt - now)) · \(SLConfig.fullDateTime(j.targetAt))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.state("info"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else {
                Text("⏰ 即将申请…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.state("info"))
            }
        } else if p.state == 4 {
            Text("即将开始 · 可加入定时")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("info"))
        } else if p.state == 6 {
            Text("还有机会 · 点申请按提示定时")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("warn"))
        } else if p.stock > 0 {
            Text("进行中 · 剩余 \(p.stock) 份")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("success"))
        } else {
            Text("暂无可申请名额")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
        }
    }

    // MARK: - 0元行

    @ViewBuilder
    private func zeroHitRow(_ p: SLZeroProduct) -> some View {
        let now = DXClock.nowServerMs()
        let task = store.grabTask(p.id)
        let nextAt = store.nextAt(of: p.id, now: now)
        let running = scheduler.runningActivityIDs.contains(p.id)
        let st = zeroStatus(p, task: task, nextAt: nextAt, now: now, running: running)
        Button {
            detailProduct = p
        } label: {
            HStack(alignment: .top, spacing: 10) {
                SLImageView(url: p.imageURL)
                    .frame(width: 62, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(p.displayTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if !p.platform.isEmpty {
                            Text(p.platform)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AppTheme.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(AppTheme.secondaryButtonBG)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text("¥\(p.priceText)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.brand)
                    }
                    Text(st.text)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.state(st.color))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 2)
                zeroActionLabel(p, task: task, now: now, running: running)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func zeroStatus(_ p: SLZeroProduct, task: SLGrabTask?, nextAt: Int64, now: Int64, running: Bool) -> (text: String, color: String) {
        if running { return ("抢购中…", "running") }
        if let t = task {
            return t.targetAt > now ? ("已预约 · 还有 \(SLConfig.countdown(t.targetAt - now))", "info") : ("已预约 · 即将执行…", "info")
        }
        if p.state == 7 || p.state == 8 { return ("已结束", "idle") }
        if p.state == 5 && p.stock > 0 { return ("可抢购 · 剩余 \(p.stock) 件", "success") }
        if nextAt > 0 { return ("即将开抢 · 还有 \(SLConfig.countdown(nextAt - now))", "info") }
        if p.state == 4 { return ("即将上线 · 点开预约", "info") }
        if p.state == 6 { return ("还有机会 · 点开查看放库存时间", "warn") }
        if p.state == 5 { return ("已抢完 · 等待下一波", "warn") }
        return ("状态 \(p.state)", "idle")
    }

    @ViewBuilder
    private func zeroActionLabel(_ p: SLZeroProduct, task: SLGrabTask?, now: Int64, running: Bool) -> some View {
        if running {
            Text("抢购中")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.brand)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else if let t = task, t.targetAt > now {
            Text("已预约")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppTheme.brand)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(AppTheme.brand, lineWidth: 1) }
        } else if p.state == 7 || p.state == 8 {
            Text("已结束")
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.secondaryButtonBG)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else if p.state == 5 && p.stock > 0 {
            Text("立即抢购")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.brand)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            Text("定时抢购")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppTheme.brand)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(AppTheme.brand, lineWidth: 1) }
        }
    }

    // MARK: - 搜索计算

    private func matchScore(title: String, platform: String, tokens: [String]) -> Int? {
        let t = title.lowercased()
        let pf = platform.lowercased()
        var best = 99
        var titleHitCount = 0
        for tok in tokens {
            if t.hasPrefix(tok) {
                best = min(best, 0)
                titleHitCount += 1
            } else if t.contains(tok) {
                best = min(best, 1)
                titleHitCount += 1
            } else if pf.contains(tok) {
                best = min(best, 3)
            } else {
                return nil
            }
        }
        if titleHitCount == tokens.count && !tokens.isEmpty {
            // 所有关键词都命中标题：多关键词优先、单关键词次之
            best = min(best, tokens.count >= 2 ? 0 : 1)
        }
        if titleHitCount == 0 {
            // 仅平台命中：平台前缀优于平台包含
            if let first = tokens.first, pf.hasPrefix(first) { best = min(best, 2) }
            return best == 99 ? 4 : best
        }
        return best
    }

    private var trialHits: [SLTrialHit] {
        let toks = tokens
        guard !toks.isEmpty else { return [] }
        var out: [SLTrialHit] = []
        for p in allTrials {
            if let s = matchScore(title: p.displayTitle, platform: p.platform, tokens: toks) {
                out.append(SLTrialHit(product: p, score: s))
            }
        }
        out.sort { a, b in
            if a.score != b.score { return a.score < b.score }
            let sa = a.product.state == 7 || a.product.state == 8 ? 1 : 0
            let sb = b.product.state == 7 || b.product.state == 8 ? 1 : 0
            if sa != sb { return sa < sb }
            return a.product.id > b.product.id
        }
        return out
    }

    private var zeroHits: [SLZeroHit] {
        let toks = tokens
        guard !toks.isEmpty else { return [] }
        var out: [SLZeroHit] = []
        for p in allZeros {
            if let s = matchScore(title: p.displayTitle, platform: p.platform, tokens: toks) {
                out.append(SLZeroHit(product: p, score: s))
            }
        }
        out.sort { a, b in
            if a.score != b.score { return a.score < b.score }
            let sa = a.product.state == 7 || a.product.state == 8 ? 1 : 0
            let sb = b.product.state == 7 || b.product.state == 8 ? 1 : 0
            if sa != sb { return sa < sb }
            let ha = a.product.state == 5 && a.product.stock > 0 ? 0 : 1
            let hb = b.product.state == 5 && b.product.stock > 0 ? 0 : 1
            if ha != hb { return ha < hb }
            return a.product.id > b.product.id
        }
        return out
    }

    // MARK: - 操作

    @MainActor
    private func loadAll() async {
        guard !loading else { return }
        loading = true
        loadError = ""
        defer {
            loading = false
            progressText = ""
        }
        let acc = store.accounts.first(where: { $0.hasSession })
        let session = acc?.session
        let uid = acc?.serverId ?? 0

        var ts: [SLTrialProduct] = []
        var page = 1
        while page <= 20 {
            progressText = "正在加载试用商品 第 \(page) 页…"
            do {
                let r = try await SLAPI.fetchTrialList(session: session, pageIndex: page, pageSize: 100)
                let existing = Set(ts.map { $0.id })
                ts.append(contentsOf: r.items.filter { !existing.contains($0.id) })
                if r.items.count < 100 || ts.count >= r.total { break }
                page += 1
            } catch {
                if ts.isEmpty { loadError = "试用商品加载失败：\(error.localizedDescription)" }
                break
            }
        }
        allTrials = ts

        var zs: [SLZeroProduct] = []
        page = 1
        while page <= 12 {
            progressText = "正在加载 0 元抢购商品 第 \(page) 页…"
            do {
                let r = try await SLAPI.fetchZeroList(session: session, userId: uid, pageIndex: page, pageSize: 100, states: nil)
                let existing = Set(zs.map { $0.id })
                zs.append(contentsOf: r.items.filter { !existing.contains($0.id) })
                if r.items.count < 100 || zs.count >= r.total { break }
                page += 1
            } catch {
                if zs.isEmpty {
                    let msg = "0元抢购商品加载失败：\(error.localizedDescription)"
                    loadError = loadError.isEmpty ? msg : loadError + "；" + msg
                }
                break
            }
        }
        allZeros = zs
        loadedAt = SLConfig.clock(DXClock.nowServerMs())
        // 缓存全部商品 ID，供隐藏批量申请自动取最新 ID 作为起点
        store.mergeCatalogIDs(ts.map { $0.id } + zs.map { $0.id })
    }

    @MainActor
    private func joinUpcoming(_ p: SLTrialProduct) async {
        guard !busyTrialIDs.contains(p.id) else { return }
        busyTrialIDs.insert(p.id)
        defer { busyTrialIDs.remove(p.id) }
        let target = await scheduler.upcomingScheduleAt(for: p)
        if target > 0 {
            let n = scheduler.scheduleTrialUpcoming(product: p, targetAt: target)
            if n > 0 {
                showToast("已加入定时：\(SLConfig.fullDateTime(target)) 自动申请（\(n) 个账号）")
            } else {
                showToast("没有已填 Cookie 的账号，无法加入定时")
            }
        } else {
            busyTrialIDs.remove(p.id)
            await applyTrial(p)
        }
    }

    @MainActor
    private func applyTrial(_ p: SLTrialProduct) async {
        guard !busyTrialIDs.contains(p.id) else { return }
        guard store.accounts.contains(where: { $0.hasSession }) else {
            showToast("请先在首页添加已登录的石榴账号")
            return
        }
        busyTrialIDs.insert(p.id)
        defer { busyTrialIDs.remove(p.id) }
        let sum = await scheduler.applyTrial(p)
        trialSummaries[p.id] = sum
        if sum.success == 0 && sum.scheduled == 0 && sum.failed == 0 {
            showToast("申请未执行（账号未就绪或该商品正在申请中）")
        } else {
            showToast("申请完成：成功 \(sum.success) · 定时 \(sum.scheduled) · 失败 \(sum.failed)")
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation { toast = text }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { toast = "" }
        }
    }
}

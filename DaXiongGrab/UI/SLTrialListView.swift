import SwiftUI

struct SLSummaryBox: Identifiable {
    let id = UUID()
    let title: String
    let summary: SLApplySummary
}

/// 试用专区（/api/Activity/activityTrial）：分页 10 条；state=4 即将开始自动加入定时，
/// 其余点「申请」按账号并发申请，提示需定时的自动创建 / 合并定时任务
struct SLTrialListView: View {
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared

    @State private var items: [SLTrialProduct] = []
    @State private var page = 1
    @State private var total = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var exhausted = false
    @State private var errorText = ""
    @State private var busyIDs: Set<Int64> = []
    @State private var summaries: [Int64: SLApplySummary] = [:]
    @State private var detailSummary: SLSummaryBox?
    @State private var scannedIDs: Set<Int64> = []
    @State private var scanning = false
    @State private var toast = ""
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                headerLine
                banner

                if loading && items.isEmpty {
                    loadingCard
                } else if items.isEmpty && !errorText.isEmpty {
                    errorCard
                } else if items.isEmpty {
                    emptyCard
                } else {
                    ForEach(items) { p in
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            trialRow(p)
                        }
                    }
                    if !exhausted {
                        HStack {
                            Spacer()
                            if loadingMore {
                                ProgressView().tint(AppTheme.brand)
                            } else {
                                Text("上拉加载更多（共 \(max(total, items.count)) 件）")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textHint)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 10)
                        .onAppear {
                            Task { await loadList(reset: false) }
                        }
                    } else {
                        Text("已加载全部 \(items.count) 件")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                }
            }
            .padding()
        }
        .background(AppTheme.bg)
        .navigationTitle("试用专区")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新") { Task { await loadList(reset: true) } }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .disabled(loading)
            }
        }
        .refreshable { await loadList(reset: true) }
        .task {
            if items.isEmpty && !loading { await loadList(reset: true) }
        }
        .sheet(item: $detailSummary) { box in
            SLApplySummarySheet(box: box)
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

    private var headerLine: some View {
        HStack(spacing: 6) {
            Text("共 \(max(total, items.count)) 件")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            if scanning {
                Text("· 正在同步即将开始商品的开放时间…")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
            }
            Spacer(minLength: 4)
            NavigationLink {
                SLBatchApplyView()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.caption2.weight(.semibold))
                    Text("批量申请")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(AppTheme.brand)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(AppTheme.brand.opacity(0.12))
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("批量试用申请")
        }
    }

    private var banner: some View {
        Text("账号：\(readyAccountText)。「申请」会用全部已登录账号同时申请；站点提示需定时（如 0 点再来）时会自动加入定时申请，到点自动执行并发通知。")
            .font(.caption2)
            .foregroundStyle(AppTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var readyAccountText: String {
        let list = store.accounts.filter { $0.hasSession }
        if list.isEmpty { return "未登录（请先回首页添加石榴账号）" }
        let names = list.prefix(3).map { store.displayName($0) }.joined(separator: "、")
        return list.count > 3 ? "\(names) 等 \(list.count) 个" : names
    }

    private var loadingCard: some View {
        HStack(spacing: 8) {
            ProgressView().tint(AppTheme.brand)
            Text("正在加载试用商品…")
                .font(.subheadline)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .dxCard()
    }

    private var errorCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AppTheme.state("warn"))
            Text("加载失败：\(errorText)")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button("重试") { Task { await loadList(reset: true) } }
                .buttonStyle(DXOutlineButton(compact: true))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .dxCard()
    }

    private var emptyCard: some View {
        Text("暂无试用商品，稍后刷新试试")
            .font(.subheadline)
            .foregroundStyle(AppTheme.textHint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
            .dxCard()
    }

    // MARK: - 单行

    private func trialRow(_ p: SLTrialProduct) -> some View {
        let now = DXClock.nowServerMs()
        let job = store.trialJob(p.id)
        let busy = busyIDs.contains(p.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                SLImageView(url: p.imageURL)
                    .frame(width: 68, height: 68)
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
                    statusLine(p, job: job, now: now)
                }
                Spacer(minLength: 2)
                rowAction(p, job: job, now: now, busy: busy)
            }
            if let sum = summaries[p.id] {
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
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: AppTheme.cardShadow.opacity(0.05), radius: 4, y: 1)
    }

    @ViewBuilder
    private func statusLine(_ p: SLTrialProduct, job: SLTrialJob?, now: Int64) -> some View {
        if p.state == 7 || p.state == 8 {
            Text("已结束")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
        } else if let j = job {
            if j.targetAt > now {
                Text("⏰ 已定时 · 还有 \(SLConfig.countdown(j.targetAt - now)) · \(SLConfig.fullDateTime(j.targetAt)) 自动申请")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.state("info"))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            } else {
                Text("⏰ 即将申请…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.state("info"))
            }
        } else if p.state == 4 {
            Text(scanning || scannedIDs.contains(p.id) ? "即将开始 · 正在同步开放时间，稍后自动加入定时" : "即将开始 · 将自动加入定时申请")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("info"))
                .lineLimit(2)
                .minimumScaleFactor(0.85)
        } else if p.state == 6 {
            Text("还有机会 · 点「申请」按提示定时")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("warn"))
        } else if p.stock > 0 {
            Text("剩余 \(p.stock) 份")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state("success"))
        } else {
            Text("暂无可申请名额")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
        }
    }

    @ViewBuilder
    private func rowAction(_ p: SLTrialProduct, job: SLTrialJob?, now: Int64, busy: Bool) -> some View {
        if p.state == 7 || p.state == 8 {
            Text("已结束")
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
                .padding(.horizontal, 8)
                .frame(height: 30)
                .background(AppTheme.secondaryButtonBG)
                .clipShape(RoundedRectangle(cornerRadius: 9))
        } else if busy {
            ProgressView()
                .tint(AppTheme.brand)
                .frame(width: 58, height: 34)
        } else if let j = job, j.targetAt > now {
            Button("已定时") {
                showToast("「\(p.displayTitle)」将于 \(SLConfig.fullDateTime(j.targetAt)) 自动申请")
            }
            .buttonStyle(DXOutlineButton(compact: true))
        } else if p.state == 4 {
            Button("加入定时") {
                Task { await joinUpcoming(p) }
            }
            .buttonStyle(DXPrimaryButton(compact: true))
        } else {
            Button("申请") {
                Task { await applyProduct(p) }
            }
            .buttonStyle(DXPrimaryButton(compact: true))
        }
    }

    // MARK: - 加载 / 扫描即将开始

    @MainActor
    private func loadList(reset: Bool) async {
        if reset {
            guard !loading else { return }
            loading = true
            errorText = ""
            exhausted = false
        } else {
            guard !loading, !loadingMore, !exhausted else { return }
            loadingMore = true
        }
        let targetPage = reset ? 1 : page + 1
        let acc = store.accounts.first(where: { $0.hasSession })
        defer {
            loading = false
            loadingMore = false
        }
        do {
            let res = try await SLAPI.fetchTrialList(session: acc?.session, pageIndex: targetPage, pageSize: SLConfig.trialPageSize)
            if reset {
                items = res.items
                scannedIDs.removeAll()
            } else {
                let existing = Set(items.map { $0.id })
                items.append(contentsOf: res.items.filter { !existing.contains($0.id) })
            }
            total = res.total
            page = targetPage
            exhausted = res.items.count < SLConfig.trialPageSize || items.count >= res.total
            store.mergeCatalogIDs(res.items.map { $0.id })
            let batch = res.items
            Task { @MainActor in await scanUpcoming(batch) }
        } catch {
            if reset { errorText = error.localizedDescription }
        }
    }

    /// state=4 即将开始且尚未定时的商品：计算开放时间并自动加入定时（全部有 Cookie 账号）
    @MainActor
    private func scanUpcoming(_ list: [SLTrialProduct]) async {
        guard !scanning else { return }
        guard store.accounts.contains(where: { $0.hasSession }) else { return }
        let targets = list.filter { $0.state == 4 && store.trialJob($0.id) == nil && !scannedIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        scanning = true
        defer { scanning = false }
        for p in targets {
            if Task.isCancelled { break }
            scannedIDs.insert(p.id)
            let at = await scheduler.upcomingScheduleAt(for: p)
            if at > 0 {
                _ = scheduler.scheduleTrialUpcoming(product: p, targetAt: at)
            }
        }
    }

    @MainActor
    private func joinUpcoming(_ p: SLTrialProduct) async {
        guard !busyIDs.contains(p.id) else { return }
        busyIDs.insert(p.id)
        defer { busyIDs.remove(p.id) }
        let target = await scheduler.upcomingScheduleAt(for: p)
        if target > 0 {
            let n = scheduler.scheduleTrialUpcoming(product: p, targetAt: target)
            if n > 0 {
                showToast("已加入定时：\(SLConfig.fullDateTime(target)) 自动申请（\(n) 个账号）")
            } else {
                showToast("没有已填 Cookie 的账号，无法加入定时")
            }
        } else {
            busyIDs.remove(p.id)
            await applyProduct(p)
        }
    }

    @MainActor
    private func applyProduct(_ p: SLTrialProduct) async {
        guard !busyIDs.contains(p.id) else { return }
        guard store.accounts.contains(where: { $0.hasSession }) else {
            showToast("请先在首页添加已登录的石榴账号")
            return
        }
        busyIDs.insert(p.id)
        defer { busyIDs.remove(p.id) }
        let sum = await scheduler.applyTrial(p)
        summaries[p.id] = sum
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

/// 单次申请结果详情：列出每个账号的 ✓ 成功 / ⏰ 定时 / ✗ 失败
struct SLApplySummarySheet: View {
    let box: SLSummaryBox
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        summaryChip("成功", box.summary.success, "success")
                        summaryChip("定时", box.summary.scheduled, "info")
                        summaryChip("失败", box.summary.failed, "error")
                    }
                    if box.summary.outcomes.isEmpty {
                        Text("没有账号结果")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textHint)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                    } else {
                        ForEach(box.summary.outcomes.indices, id: \.self) { idx in
                            let item = box.summary.outcomes[idx]
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: iconName(item.result.outcome))
                                    .foregroundStyle(colorOf(item.result.outcome))
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(AppTheme.textPrimary)
                                    Text(item.result.brief)
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppTheme.logBG)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle(box.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func summaryChip(_ title: String, _ count: Int, _ color: String) -> some View {
        VStack(spacing: 2) {
            Text("\(count)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(AppTheme.state(color))
            Text(title)
                .font(.caption2)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func iconName(_ o: SLApplyResult.Outcome) -> String {
        switch o {
        case .success: return "checkmark.circle.fill"
        case .midnight: return "clock.badge.fill"
        case .authExpired: return "person.crop.circle.badge.xmark"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func colorOf(_ o: SLApplyResult.Outcome) -> Color {
        switch o {
        case .success: return AppTheme.state("success")
        case .midnight: return AppTheme.state("info")
        case .authExpired, .failed: return AppTheme.state("error")
        }
    }
}

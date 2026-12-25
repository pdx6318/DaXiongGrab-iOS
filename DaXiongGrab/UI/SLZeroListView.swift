import SwiftUI

/// 0元抢购列表排序模式
enum SLZeroSortMode: Int, CaseIterable, Identifiable {
    case stockFirst = 0
    case inStockOnly = 1
    case upcoming = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .stockFirst: return "有库存优先"
        case .inStockOnly: return "仅看有库存"
        case .upcoming: return "即将开始"
        }
    }
}

/// 0元抢购商品列表（/api/Activity/lowPrice）：有库存优先 → 即将开抢 → 即将上线 → 已抢完 → 已结束
struct SLZeroListView: View {
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared

    @State private var items: [SLZeroProduct] = []
    @State private var page = 1
    @State private var total = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var exhausted = false
    @State private var errorText = ""
    @State private var mode: SLZeroSortMode = .stockFirst
    @State private var detailProduct: SLZeroProduct?
    @State private var refreshedClock = ""

    var body: some View {
        let list = visibleItems
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Picker("排序", selection: $mode) {
                    ForEach(SLZeroSortMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                headerLine(listCount: list.count)

                if loading && items.isEmpty {
                    loadingCard
                } else if items.isEmpty && !errorText.isEmpty {
                    errorCard
                } else if list.isEmpty {
                    emptyCard
                } else {
                    ForEach(list) { p in
                        SLZeroRow(product: p) { detailProduct = p }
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
                    } else if items.count > 0 {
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
        .navigationTitle("0元抢购")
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
        .sheet(item: $detailProduct) { p in
            SLZeroDetailSheet(product: p)
        }
    }

    private var readyAccounts: [SLAccount] {
        store.accounts.filter { $0.isReady }
    }

    private func headerLine(listCount: Int) -> some View {
        HStack(spacing: 6) {
            Text("共 \(max(total, items.count)) 件 · 当前显示 \(listCount) 件")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            if !refreshedClock.isEmpty {
                Text("· 更新于 \(refreshedClock)")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
            }
            Spacer(minLength: 2)
            Text("整点后 \(store.grabOffsetSec) 秒发起")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
        }
    }

    private var loadingCard: some View {
        HStack(spacing: 8) {
            ProgressView().tint(AppTheme.brand)
            Text("正在加载 0 元抢购商品…")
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
        Text(mode == .inStockOnly ? "当前没有有库存的商品，试试其他排序" : "暂无可显示的商品")
            .font(.subheadline)
            .foregroundStyle(AppTheme.textHint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
            .dxCard()
    }

    // MARK: - 加载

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
        let acc = readyAccounts.first
        defer {
            loading = false
            loadingMore = false
        }
        do {
            let res = try await SLAPI.fetchZeroList(session: acc?.session, userId: acc?.serverId ?? 0,
                                                    pageIndex: targetPage, pageSize: SLConfig.zeroPageSize, states: nil)
            if reset {
                items = res.items
            } else {
                let existing = Set(items.map { $0.id })
                items.append(contentsOf: res.items.filter { !existing.contains($0.id) })
            }
            total = res.total
            page = targetPage
            exhausted = res.items.count < SLConfig.zeroPageSize || items.count >= res.total
            refreshedClock = SLConfig.clock(DXClock.nowServerMs())
            if reset {
                // 清掉已不存在的 nextMap 缓存，避免列表显示过期的下一波时间
                let valid = Set(res.items.map { $0.id })
                var map: [Int64: [Int64]] = [:]
                for (k, v) in store.nextMap where valid.contains(k) { map[k] = v }
                if map.count != store.nextMap.count {
                    store.nextMap = map
                    store.save()
                }
            }
            store.mergeCatalogIDs(res.items.map { $0.id })
            let batch = res.items
            Task { @MainActor in await fillNextMap(for: batch) }
        } catch {
            if reset { errorText = error.localizedDescription }
        }
    }

    /// 对即将上线 / 还有机会 / 已抢完的商品补拉详情，缓存下一波放库存时间（count_stock>0 && count_down>0）
    @MainActor
    private func fillNextMap(for list: [SLZeroProduct]) async {
        let acc = readyAccounts.first
        let session = acc?.session
        let uid = acc?.serverId ?? 0
        let candidates = list.filter { p in
            guard p.state != 7 && p.state != 8 else { return false }
            if p.state == 4 || p.state == 6 { return true }
            if p.state == 5 { return p.stock <= 0 && store.nextAt(of: p.id) == 0 }
            return false
        }
        guard !candidates.isEmpty else { return }
        var idx = 0
        while idx < candidates.count {
            let batch = Array(candidates[idx..<min(idx + 6, candidates.count)])
            idx += 6
            let results: [(Int64, Int64, Int64)] = await withTaskGroup(of: (Int64, Int64, Int64).self) { group in
                for p in batch {
                    group.addTask {
                        let d = await SLAPI.fetchActivityDetail(session: session, userId: uid, activityId: p.id)
                        guard d.ok, d.countStock > 0, d.countDown > 0 else { return (p.id, 0, 0) }
                        let base = d.serverDateMs > 0 ? d.serverDateMs : DXClock.nowServerMs()
                        return (p.id, base + d.countDown * 1000, 1)
                    }
                }
                var out: [(Int64, Int64, Int64)] = []
                for await r in group { out.append(r) }
                return out
            }
            var changed = false
            for (id, nextAt, ok) in results where ok > 0 && nextAt > 0 {
                store.setNext(id: id, nextAt: nextAt)
                changed = true
            }
            if changed { store.save() }
        }
    }

    // MARK: - 排序

    @MainActor
    private func tier(_ p: SLZeroProduct, now: Int64) -> Int {
        if p.state == 7 || p.state == 8 { return 5 }
        if p.state == 5 && p.stock > 0 { return 0 }
        if store.nextAt(of: p.id, now: now) > 0 { return 1 }
        if p.state == 4 || p.state == 6 { return 2 }
        if p.state == 5 { return 3 }
        return 4
    }

    @MainActor
    private var visibleItems: [SLZeroProduct] {
        // 使用非监听时钟：列表排序不随 0.5 秒倒计时全局重算（倒计时由行内 TimelineView 局部刷新）
        let now = DXClock.nowServerMs()
        let filtered: [SLZeroProduct]
        switch mode {
        case .stockFirst:
            filtered = items
        case .inStockOnly:
            filtered = items.filter { $0.stock > 0 && $0.state != 7 && $0.state != 8 }
        case .upcoming:
            filtered = items.filter { store.nextAt(of: $0.id, now: now) > 0 || $0.state == 4 || $0.state == 6 }
        }
        return filtered.sorted { a, b in
            let ta = tier(a, now: now)
            let tb = tier(b, now: now)
            if ta != tb { return ta < tb }
            switch ta {
            case 0:
                if a.stock != b.stock { return a.stock > b.stock }
                return a.id > b.id
            case 1, 2:
                let na = store.nextAt(of: a.id, now: now)
                let nb = store.nextAt(of: b.id, now: now)
                let la = na > 0 ? na : Int64.max
                let lb = nb > 0 ? nb : Int64.max
                if la != lb { return la < lb }
                return a.id > b.id
            default:
                return a.id > b.id
            }
        }
    }
}

// MARK: - 列表行

struct SLZeroRow: View {
    let product: SLZeroProduct
    var isSeckill: Bool = false
    let onTap: () -> Void

    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared

    private var displayPrice: String {
        isSeckill ? product.seckillPriceText : product.priceText
    }

    /// 抢购秒杀原价（划线价）：优先 u_price；u_price 缺失时用 补贴价 + 补贴金额 反推
    private var originalPriceText: String? {
        guard isSeckill else { return nil }
        let u = product.uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty, let uv = Double(u), let dv = Double(product.seckillPriceText), uv > dv { return u }
        if let dv = Double(product.seckillPriceText), let rv = Double(product.rPayment), rv > 0 {
            let uv = dv + rv
            if uv > dv { return String(format: "%.2f", uv) }
        }
        return nil
    }

    var body: some View {
        let task = store.grabTask(product.id)
        let running = scheduler.runningActivityIDs.contains(product.id)
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                SLImageView(url: product.imageURL)
                    .frame(width: 68, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(product.displayTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !product.platform.isEmpty || (isSeckill && product.subsidyText != nil) {
                        HStack(spacing: 6) {
                            if !product.platform.isEmpty {
                                Text(product.platform)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AppTheme.textSecondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(AppTheme.secondaryButtonBG)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            if isSeckill, let sub = product.subsidyText {
                                Text("补贴 ¥\(sub)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(AppTheme.brand)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(AppTheme.brandSoft)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }
                    HStack(spacing: 4) {
                        if isSeckill {
                            if let orig = originalPriceText {
                                Text("原价")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.textHint)
                                Text("¥\(orig)")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.textHint)
                                    .strikethrough()
                            }
                            Text("补贴价")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.brand)
                            Text("¥\(displayPrice)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.brand)
                        } else {
                            Text("¥\(displayPrice)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.brand)
                        }
                    }
                    SLZeroStatusText(product: product, task: task, running: running)
                }
                Spacer(minLength: 2)
                actionBadge(task: task, running: running)
            }
            .padding(10)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: AppTheme.cardShadow.opacity(0.05), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func actionBadge(task: SLGrabTask?, running: Bool) -> some View {
        if running {
            Text("抢购中")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.brand)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else if task != nil {
            Text("已预约")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppTheme.brand)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .overlay {
                    RoundedRectangle(cornerRadius: 8).stroke(AppTheme.brand, lineWidth: 1)
                }
        } else if product.state == 5 && product.stock > 0 {
            Text(isSeckill ? "去抢购" : "立即抢购")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.brand)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else if product.state == 7 || product.state == 8 {
            Text("已结束")
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppTheme.textHint)
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(AppTheme.secondaryButtonBG)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            Text("预约")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppTheme.brand)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .overlay {
                    RoundedRectangle(cornerRadius: 8).stroke(AppTheme.brand, lineWidth: 1)
                }
        }
    }
}

/// 行内状态文字：仅这一小块每秒倒计时刷新，避免整张列表行 / 列表随全局时钟重算
private struct SLZeroStatusText: View {
    let product: SLZeroProduct
    let task: SLGrabTask?
    let running: Bool
    @Bindable private var store = SLStore.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = DXClock.nowServerMs()
            let st = statusInfo(now: now)
            Text(st.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.state(st.color))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func statusInfo(now: Int64) -> (text: String, color: String) {
        if running { return ("抢购中…", "running") }
        if let t = task {
            if t.targetAt > now {
                return ("已预约 · 还有 \(SLConfig.countdown(t.targetAt - now))", "info")
            }
            return ("已预约 · 即将执行…", "info")
        }
        if product.state == 7 || product.state == 8 { return ("已结束", "idle") }
        if product.state == 5 && product.stock > 0 { return ("可抢购 · 剩余 \(product.stock) 件", "success") }
        let nextAt = store.nextAt(of: product.id, now: now)
        if nextAt > 0 { return ("即将开抢 · 还有 \(SLConfig.countdown(nextAt - now))", "info") }
        if product.state == 4 { return ("即将上线 · 待放库存", "info") }
        if product.state == 6 { return ("还有机会 · 点开查看放库存时间", "warn") }
        if product.state == 5 { return ("已抢完 · 等待下一波", "warn") }
        return ("状态 \(product.state)", "idle")
    }
}

// MARK: - 商品详情 / 预约 / 立即抢购

struct SLZeroDetailSheet: View {
    let product: SLZeroProduct
    var isSeckill: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared

    @State private var detail: SLActivityDetail?
    @State private var loading = true
    @State private var selectedIDs: Set<UUID> = []
    @State private var didInitSelection = false
    @State private var actionMessage = ""
    @State private var toast = ""
    @State private var toastTask: Task<Void, Never>?
    @State private var confirmGrab = false
    @State private var busyReserve = false

    private var readyAccounts: [SLAccount] {
        store.accounts.filter { $0.isReady }
    }

    private var titleText: String {
        if let d = detail, !d.title.trimmingCharacters(in: .whitespaces).isEmpty { return d.title }
        return product.displayTitle
    }

    private var imageURL: URL? {
        if let d = detail, !d.img.isEmpty { return SLConfig.imageURL(d.img) }
        return product.imageURL
    }

    private var platformText: String {
        if let d = detail, !d.platform.isEmpty { return d.platform }
        return product.platform
    }

    private var priceText: String {
        if isSeckill { return product.seckillPriceText }
        if let d = detail, !d.rPayment.trimmingCharacters(in: .whitespaces).isEmpty { return d.rPayment }
        return product.priceText
    }

    /// 抢购秒杀详情原价（划线价）
    private var seckillOriginalPrice: String? {
        guard isSeckill else { return nil }
        let u = product.uPrice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty, let uv = Double(u), let dv = Double(product.seckillPriceText), uv > dv { return u }
        if let dv = Double(product.seckillPriceText), let rv = Double(product.rPayment), rv > 0 {
            let uv = dv + rv
            if uv > dv { return String(format: "%.2f", uv) }
        }
        return nil
    }

    private var canGrabNow: Bool {
        guard let d = detail, d.ok else { return false }
        return d.state == 5 && d.stock > 0
    }

    private var canReserve: Bool {
        guard let d = detail, d.ok else { return false }
        return d.countDown > 0 && d.countStock > 0 && (d.state == 4 || d.state == 6)
    }

    var body: some View {
        let now = store.nowServerMs
        let task = store.grabTask(product.id)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    topCard
                    detailCard(now: now)
                    if let t = task { taskCard(t, now: now) }
                    accountsCard
                    actionArea(task: task)
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle(isSeckill ? "抢购秒杀详情" : "0元抢购详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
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
                        .padding(.bottom, 22)
                }
            }
            .task {
                await loadDetail()
                initSelectionIfNeeded()
            }
            .confirmationDialog("确认立即抢购？", isPresented: $confirmGrab) {
                Button("立即抢购") { startGrabNow() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将使用已选的 \(selectedAccounts.count) 个账号立即向站点发起\(isSeckill ? "秒杀" : " 0 元抢购")请求，是否继续？")
            }
        }
    }

    // MARK: 子卡片

    private var topCard: some View {
        HStack(alignment: .top, spacing: 12) {
            SLImageView(url: imageURL)
                .frame(width: 92, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 6) {
                Text(titleText)
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(3)
                HStack(spacing: 6) {
                    if !platformText.isEmpty {
                        Text(platformText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.secondaryButtonBG)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    if isSeckill {
                        if let orig = seckillOriginalPrice {
                            Text("原价")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                            Text("¥\(orig)")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                                .strikethrough()
                        }
                        Text("补贴价")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AppTheme.brand)
                        Text("¥\(priceText)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(AppTheme.brand)
                    } else {
                        Text("¥\(priceText)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(AppTheme.brand)
                    }
                }
                Text("商品ID \(product.id)")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            }
            Spacer(minLength: 0)
        }
        .dxCard()
    }

    private func detailCard(now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading && detail == nil {
                HStack(spacing: 8) {
                    ProgressView().tint(AppTheme.brand)
                    Text("正在获取实时详情…")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if let d = detail, d.ok {
                if isSeckill, let sub = product.subsidyText {
                    infoRow("补贴金额", "¥\(sub)", color: "warn")
                }
                infoRow("当前状态", stateLabel(d), color: stateColor(d.state))
                infoRow("实时库存", "\(d.stock) 件")
                infoRow("每轮放库存", "\(d.countStock) 件")
                if d.countDown > 0 {
                    let boundary = SLConfig.releaseBoundary(detail: d, fallbackNow: now)
                    let target = SLConfig.computeTarget(detail: d, offsetSec: store.grabOffsetSec, fallbackNow: now)
                    infoRow("下一波放库存", "\(SLConfig.fullDateTime(boundary))（还有 \(SLConfig.countdown(boundary - now))）", color: "info")
                    infoRow("预计发起时刻", "\(SLConfig.fullDateTime(target))（整点后 \(store.grabOffsetSec) 秒）", color: "info")
                } else {
                    infoRow("下一波放库存", "暂无（count_down=0）")
                }
            } else {
                VStack(spacing: 8) {
                    Text("获取详情失败：\(detail?.message ?? "网络异常")")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("error"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("重新获取") { Task { await loadDetail() } }
                        .buttonStyle(DXOutlineButton(compact: true))
                }
            }
        }
        .dxCard()
    }

    private func infoRow(_ title: String, _ value: String, color: String = "idle") -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(color == "idle" ? AppTheme.textPrimary : AppTheme.state(color))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func taskCard(_ t: SLGrabTask, now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock.badge.checkmark.fill")
                    .foregroundStyle(AppTheme.brand)
                Text("已预约抢购")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Button("取消预约") {
                    scheduler.cancelGrab(t.activityId)
                    showToast("已取消预约")
                }
                .buttonStyle(DXSecondaryButton(compact: true))
            }
            Text(t.targetAt > now
                 ? "将于 \(SLConfig.fullDateTime(t.targetAt)) 发起（还有 \(SLConfig.countdown(t.targetAt - now))）"
                 : "即将执行…")
                .font(.caption)
                .foregroundStyle(AppTheme.state("info"))
            Text("整点后 \(t.offsetSec) 秒 · 参与账号：\(t.accountIDs.map { store.displayName(id: $0) }.joined(separator: "、"))")
                .font(.caption2)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.brandSoft)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var accountsCard: some View {
        let ready = readyAccounts
        let selectedCount = selectedAccounts.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("参与账号（已选 \(selectedCount)/\(ready.count)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Button("全选") {
                    selectedIDs = Set(ready.map { $0.id })
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.brand)
                .buttonStyle(.plain)
                .disabled(ready.isEmpty)
                Button("清空") {
                    selectedIDs.removeAll()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
                .buttonStyle(.plain)
                .disabled(ready.isEmpty)
            }
            if ready.isEmpty {
                Text("暂无已就绪账号（需要 Cookie 与账号ID），请先返回首页添加或编辑账号。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(ready) { acc in
                    accountRow(acc)
                }
            }
        }
        .dxCard()
    }

    private func accountRow(_ acc: SLAccount) -> some View {
        let selected = selectedIDs.contains(acc.id)
        return Button {
            if selected { selectedIDs.remove(acc.id) } else { selectedIDs.insert(acc.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AppTheme.brand : AppTheme.textHint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.displayName(acc))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("ID \(acc.serverId)" + (acc.nickname.isEmpty ? "" : " · \(acc.nickname)"))
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(selected ? AppTheme.brandSoft : AppTheme.logBG)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func actionArea(task: SLGrabTask?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !actionMessage.isEmpty {
                Text(actionMessage)
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if task == nil {
                if canGrabNow {
                    Button {
                        actionMessage = ""
                        guard !selectedAccounts.isEmpty else {
                            actionMessage = "请至少选择一个已就绪账号"
                            return
                        }
                        confirmGrab = true
                    } label: {
                        HStack {
                            if scheduler.runningActivityIDs.contains(product.id) { ProgressView().tint(.white) }
                            Text(scheduler.runningActivityIDs.contains(product.id) ? "抢购中…" : "立即抢购")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DXPrimaryButton())
                    .disabled(selectedAccounts.isEmpty || scheduler.runningActivityIDs.contains(product.id))
                } else if canReserve {
                    Button {
                        reserve()
                    } label: {
                        HStack {
                            if busyReserve { ProgressView().tint(.white) }
                            Text(busyReserve ? "预约中…" : "预约抢购（整点后 \(store.grabOffsetSec) 秒发起）")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DXPrimaryButton())
                    .disabled(selectedAccounts.isEmpty || busyReserve)
                } else {
                    Text(loading ? "正在获取商品状态…" : "当前暂不可预约 / 立即抢购：未到放库存时间、库存未开放或活动已结束，可稍后刷新查看。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(AppTheme.bannerBG)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            Button {
                Task { await loadDetail() }
            } label: {
                HStack {
                    if loading { ProgressView().tint(AppTheme.brand) }
                    Text(loading ? "刷新中…" : "刷新商品状态")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(DXOutlineButton())
            .disabled(loading)
        }
    }

    private var selectedAccounts: [SLAccount] {
        readyAccounts.filter { selectedIDs.contains($0.id) }
    }

    private func initSelectionIfNeeded() {
        guard !didInitSelection else {
            // 账号列表可能变化：剔除已不存在的选择
            let valid = Set(readyAccounts.map { $0.id })
            selectedIDs = selectedIDs.intersection(valid)
            return
        }
        didInitSelection = true
        let valid = Set(readyAccounts.map { $0.id })
        selectedIDs = valid
    }

    @MainActor
    private func loadDetail() async {
        loading = true
        actionMessage = ""
        let acc = readyAccounts.first
        let d = await SLAPI.fetchActivityDetail(session: acc?.session, userId: acc?.serverId ?? 0, activityId: product.id)
        detail = d
        if d.ok, d.countStock > 0, d.countDown > 0 {
            let base = d.serverDateMs > 0 ? d.serverDateMs : DXClock.nowServerMs()
            store.setNext(id: product.id, nextAt: base + d.countDown * 1000)
            store.save()
        }
        loading = false
        initSelectionIfNeeded()
    }

    private func reserve() {
        actionMessage = ""
        guard let d = detail, d.ok else {
            actionMessage = "请先刷新获取商品实时详情"
            return
        }
        let ids = selectedAccounts.map { $0.id }
        guard !ids.isEmpty else {
            actionMessage = "请至少选择一个已就绪账号"
            return
        }
        busyReserve = true
        defer { busyReserve = false }
        if let msg = scheduler.reserveGrab(product: product, detail: d, offsetSec: store.grabOffsetSec, accountIDs: ids) {
            showToast(msg)
        } else {
            actionMessage = "预约失败：开放时间已过或没有可用账号，请刷新后重试"
        }
    }

    private func startGrabNow() {
        actionMessage = ""
        let ids = selectedAccounts.map { $0.id }
        guard !ids.isEmpty else {
            actionMessage = "请至少选择一个已就绪账号"
            return
        }
        let d = detail
        let title = (d?.title.isEmpty == false ? d!.title : product.displayTitle)
        let img = (d?.img.isEmpty == false ? d!.img : product.img)
        let pf = (d?.platform.isEmpty == false ? d!.platform : product.platform)
        scheduler.grabNow(activityId: product.id, title: title, img: img, platform: pf, accountIDs: ids) { success, failed in
            showToast("抢购完成：成功 \(success) · 失败 \(failed)")
        }
        showToast("已发起抢购，正在执行…")
    }

    private func stateLabel(_ d: SLActivityDetail) -> String {
        switch d.state {
        case 4: return "即将开始（待放库存）"
        case 5: return d.stock > 0 ? "进行中 · 可抢购" : "进行中 · 已抢完"
        case 6: return "还有机会（可预约下一波）"
        case 7, 8: return "已结束"
        default: return "状态 \(d.state)"
        }
    }

    private func stateColor(_ state: Int) -> String {
        switch state {
        case 4: return "info"
        case 5: return "success"
        case 6: return "warn"
        case 7, 8: return "idle"
        default: return "idle"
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

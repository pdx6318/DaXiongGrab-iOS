import SwiftUI

/// 商品筛选：全部（进行中 + 即将开始合并）、进行中、即将开始
enum ProductFilter: Int, CaseIterable, Identifiable {
    case all = 0
    case ongoing = 1
    case upcoming = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .ongoing: return "进行中"
        case .upcoming: return "即将开始"
        }
    }
}

/// 商品操作：立即抢购 / 定时抢购
private enum ProductAction {
    case runNow
    case schedule

    var title: String { self == .runNow ? "立即抢购" : "定时抢购" }
    var verb: String { self == .runNow ? "抢购" : "定时" }
}

private struct ChooserRequest: Identifiable {
    let id = UUID()
    let product: Product
    let action: ProductAction
}

struct ProductListView: View {
    /// nil 表示从首页进入（需选账号）；非 nil 表示为该账号直接操作
    let targetAccountID: UUID?
    let initialFilter: ProductFilter
    let autoFocusSearch: Bool
    let onScheduled: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = DXStore.shared
    @State private var items: [Product] = []
    @State private var query = ""
    @State private var filter: ProductFilter
    @State private var page = 1
    @State private var total = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var exhausted = false
    @State private var needsReload = false
    @State private var errorText = ""
    @State private var chooser: ChooserRequest?
    @State private var toast = ""
    @State private var sessionVerified = false
    @State private var nowMs: Int64 = DXClock.nowServerMs()
    @FocusState private var searchFocused: Bool

    private var scheduler: DXScheduler { DXScheduler.shared }

    init(targetAccountID: UUID?,
         initialFilter: ProductFilter = .upcoming,
         autoFocusSearch: Bool = false,
         onScheduled: @escaping () -> Void) {
        self.targetAccountID = targetAccountID
        self.initialFilter = initialFilter
        self.autoFocusSearch = autoFocusSearch
        self.onScheduled = onScheduled
        _filter = State(initialValue: initialFilter)
    }

    private var subtitle: String {
        if let id = targetAccountID, let acc = store.account(id) {
            return "为「\(store.displayName(acc))」选商品 · 仅显示该账号可抢（已带 Cookie）"
        }
        return "即将开始可点「定时」到点自动开抢 · 已开抢可点「抢购」· 定时前先校验账号能否抢"
    }

    private var targetSession: String {
        guard let id = targetAccountID, let acc = store.account(id) else { return "" }
        return DXConfig.extractSessionValue(acc.session) ?? ""
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            filterBar

            if !toast.isEmpty {
                Text(toast)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AppTheme.brand)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    if loading && items.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载商品…").font(.subheadline).foregroundStyle(AppTheme.textSecondary)
                        }
                        .padding(.top, 40)
                    } else if !errorText.isEmpty && items.isEmpty {
                        VStack(spacing: 8) {
                            Text("加载失败：\(errorText)\n点击重试")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.textSecondary)
                                .multilineTextAlignment(.center)
                            Button("重新加载") { Task { await load(reset: true) } }
                                .buttonStyle(DXOutlineButton())
                        }
                        .padding(.top, 40)
                    } else if items.isEmpty {
                        Text(trimmedQuery.isEmpty ? "暂无商品" : "没有找到包含「\(trimmedQuery)」的商品")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(.top, 40)
                    } else {
                        ForEach(items) { product in
                            ProductRow(product: product,
                                       nowServerMs: nowMs,
                                       scheduledText: scheduledText(for: product),
                                       onRun: { act(.runNow, on: product) },
                                       onSchedule: { act(.schedule, on: product) })
                        }
                        if loadingMore {
                            ProgressView("加载中…").padding()
                        } else if !exhausted && items.count < total {
                            ProgressView()
                                .padding()
                                .onAppear { Task { await load(reset: false) } }
                        } else {
                            Text("没有更多了")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                                .padding()
                        }
                    }
                }
                .padding()
            }
            .refreshable { await load(reset: true) }
        }
        .background(AppTheme.bg)
        .navigationTitle("0元购商品")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 列表内统一每秒刷新倒计时（不再为每行单独创建 TimelineView，避免嵌套时间线导致偶发闪退）
            while !Task.isCancelled {
                nowMs = DXClock.nowServerMs()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        .task { await load(reset: true) }
        .onChange(of: filter) { _, _ in
            Task { await load(reset: true) }
        }
        .onChange(of: query) { _, newValue in
            // 输入停顿 0.5 秒自动搜索；清空立即恢复全部
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { await load(reset: true) }
            } else {
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if query == newValue { await load(reset: true) }
                }
            }
        }
        .onAppear {
            if autoFocusSearch {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    searchFocused = true
                }
            }
        }
        .sheet(item: $chooser) { req in
            AccountChooserSheet(product: req.product, action: req.action, accounts: store.accounts, store: store) { ids in
                apply(req.action, product: req.product, accountIDs: ids)
            }
        }
    }

    // MARK: - 顶部搜索与筛选

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textHint)
                TextField("搜索全部商品，如：抽纸、毛巾", text: $query)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled(true)
                    .autocapitalization(.none)
                    .onSubmit {
                        searchFocused = false
                        Task { await load(reset: true) }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textHint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(AppTheme.inputBG)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(AppTheme.inputStroke, lineWidth: 1)
            }

            Button("搜索") {
                searchFocused = false
                Task { await load(reset: true) }
            }
            .buttonStyle(DXPrimaryButton(compact: true))
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(AppTheme.card)
    }

    private var filterBar: some View {
        VStack(spacing: 6) {
            Picker("筛选", selection: $filter) {
                ForEach(ProductFilter.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)

            HStack(spacing: 8) {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button("刷新") { Task { await load(reset: true) } }
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.brand)
            }
            .padding(.horizontal, 14)
        }
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(AppTheme.card)
    }

    // MARK: - 数据加载

    private func load(reset: Bool) async {
        if loading || loadingMore {
            if reset { needsReload = true }
            return
        }
        // 从账号进入选商品：必须带该账号 Cookie，站点才会只返回该账号能看到的商品；
        // 先复验登录态，Cookie 失效时站点会退回匿名全量列表，不能当成该账号可选。
        var session = ""
        if targetAccountID != nil {
            guard let s = DXConfig.extractSessionValue(targetSession) else {
                if reset {
                    items = []
                    total = 0
                    exhausted = true
                    errorText = "该账号尚未登录，请返回首页点击「登陆」"
                }
                return
            }
            session = s
            if reset && !sessionVerified {
                let state = await DXAPI.checkSession(session)
                if state == .invalid {
                    items = []
                    total = 0
                    exhausted = true
                    errorText = "该账号登录已过期，请返回首页点击「登陆」重新登录"
                    return
                }
                if state == .valid { sessionVerified = true }
            }
        }
        if reset {
            loading = true
            page = 1
            errorText = ""
            exhausted = false
        } else {
            loadingMore = true
        }
        let kw = trimmedQuery
        let currentFilter = filter
        let nextPage = reset ? 1 : page + 1
        let now = DXClock.nowServerMs()
        do {
            if currentFilter == .all {
                // 「全部」= 进行中 + 即将开始合并去重（站点 status=0 的默认列表并不完整）
                async let ongoingReq = DXAPI.fetchProducts(status: 1, keywords: kw, pageNo: nextPage, pageSize: 20, session: session)
                async let upcomingReq = DXAPI.fetchProducts(status: 2, keywords: kw, pageNo: nextPage, pageSize: 20, session: session)
                let ongoingPage = try await ongoingReq
                let upcomingPage = try await upcomingReq
                if let offset = ongoingPage.offsetMs ?? upcomingPage.offsetMs {
                    DXClock.shared.forceUpdate(offset)
                }
                var merged = ongoingPage.items + upcomingPage.items
                var seen = Set<String>()
                merged = merged.filter { seen.insert($0.tId).inserted }
                merged.sort { lhs, rhs in
                    let lFuture = lhs.startAtMs > now
                    let rFuture = rhs.startAtMs > now
                    if lFuture != rFuture { return lFuture }
                    if lhs.startAtMs != rhs.startAtMs {
                        return lFuture ? lhs.startAtMs < rhs.startAtMs : lhs.startAtMs > rhs.startAtMs
                    }
                    return lhs.tId < rhs.tId
                }
                let newTotal = ongoingPage.total + upcomingPage.total
                if reset {
                    items = merged
                    page = 1
                    if merged.isEmpty { exhausted = true }
                } else {
                    let existing = Set(items.map { $0.tId })
                    let added = merged.filter { !existing.contains($0.tId) }
                    items.append(contentsOf: added)
                    page += 1
                    if added.isEmpty { exhausted = true }
                }
                total = max(newTotal, items.count)
            } else {
                let status = currentFilter == .ongoing ? 1 : 2
                let result = try await DXAPI.fetchProducts(status: status, keywords: kw, pageNo: nextPage, pageSize: 20, session: session)
                if let offset = result.offsetMs { DXClock.shared.forceUpdate(offset) }
                if reset {
                    var seen = Set<String>()
                    items = result.items.filter { seen.insert($0.tId).inserted }
                    page = 1
                    if items.isEmpty { exhausted = true }
                } else {
                    let existing = Set(items.map { $0.tId })
                    var seenPage = existing
                    let added = result.items.filter { seenPage.insert($0.tId).inserted }
                    items.append(contentsOf: added)
                    page += 1
                    if added.isEmpty || result.items.isEmpty { exhausted = true }
                }
                total = result.total
            }
            Task { await fillStocks(reset: reset, session: session) }
        } catch {
            if reset {
                errorText = error.localizedDescription
            } else {
                exhausted = true
                showToast("加载更多失败：\(error.localizedDescription)")
            }
        }
        loading = false
        loadingMore = false
        if needsReload {
            needsReload = false
            await load(reset: true)
        }
    }

    private func fillStocks(reset: Bool, session: String) async {
        let snapshot: [Product] = reset ? Array(items.prefix(10)) : Array(items.suffix(8))
        for item in snapshot {
            if Task.isCancelled { break }
            var p = item
            if await DXAPI.fillStock(&p, session: session) {
                if let idx = items.firstIndex(where: { $0.tId == p.tId }), idx < items.count {
                    items[idx] = p
                }
            }
        }
    }

    private func scheduledText(for product: Product) -> String? {
        let matched = store.jobs.filter { $0.productID == product.tId }
        if matched.isEmpty { return nil }
        if matched.count == 1 { return "已定时：\(matched[0].label)" }
        return "已定时 \(matched.count) 个"
    }

    // MARK: - 操作

    private func act(_ action: ProductAction, on product: Product) {
        if let id = targetAccountID {
            guard let acc = store.account(id) else { return }
            if let limit = store.grabLimit(accountID: id) {
                showToast("该账号近30天抢购已达上限，\(limit.untilDateText) 前不参与抢购")
                return
            }
            guard acc.hasSession else {
                showToast("该账号尚未登录，请先返回首页点击「登陆」")
                return
            }
            if action == .runNow {
                guard !acc.state.isActive else {
                    showToast("该账号正在任务中，请先停止后再操作")
                    return
                }
            } else {
                if scheduler.runningAccountIDs.contains(id) || acc.state == .running {
                    showToast("该账号正在抢购中，请等待本次任务结束")
                    return
                }
                let pending = store.jobs(for: id)
                if pending.filter({ !$0.isPriority }).count >= 2 {
                    showToast("该账号已有 2 个手动定时任务（关键词优先定时不计入），请先取消一个后再添加")
                    return
                }
                if pending.contains(where: { $0.targetServerAt == product.startAtMs - DXConfig.earlyMs }) {
                    showToast("该账号在这个开抢时间已有定时任务")
                    return
                }
            }
            if action == .schedule, !canSchedule(product) {
                return
            }
            apply(action, product: product, accountIDs: [id])
            return
        }
        chooser = ChooserRequest(product: product, action: action)
    }

    private func canSchedule(_ product: Product) -> Bool {
        if !product.isRemain || product.remainCount == 0 {
            showToast("该商品库存已抢完，无法定时")
            return false
        }
        guard product.startAtMs > 0 else {
            showToast("该商品缺少开抢时间，请直接点「抢购」")
            return false
        }
        guard product.startAtMs > DXClock.nowServerMs() + 500 else {
            showToast("该商品已开抢或即将开始，请直接点「抢购」")
            return false
        }
        return true
    }

    private func apply(_ action: ProductAction, product: Product, accountIDs: [UUID]) {
        // 过滤掉近30天抢购上限受限的账号（到期前不参与任何抢购活动）
        let allowedIDs = accountIDs.filter { store.grabLimit(accountID: $0) == nil }
        if allowedIDs.count < accountIDs.count {
            let blocked = accountIDs.count - allowedIDs.count
            showToast("已跳过 \(blocked) 个近30天抢购受限的账号")
        }
        guard !allowedIDs.isEmpty else { return }
        switch action {
        case .runNow:
            var okCount = 0
            for id in allowedIDs {
                guard var acc = store.account(id), acc.hasSession, !acc.state.isActive else { continue }
                acc.productId = product.tId
                acc.productTitle = product.title
                acc.productStartAt = product.startAtMs
                store.updateAccount(acc)
                DXScheduler.shared.runNow(accountID: id)
                okCount += 1
            }
            if okCount > 0 {
                showToast("已开始抢购：\(product.title)（\(okCount) 个账号）")
            } else {
                showToast("没有可用的已登录账号（未登录或正在任务中）")
            }
        case .schedule:
            guard canSchedule(product) else { return }
            var okCount = 0
            let target = product.startAtMs - DXConfig.earlyMs
            var skipped = 0
            for id in allowedIDs {
                guard let acc = store.account(id), acc.hasSession else { skipped += 1; continue }
                let pending = store.jobs(for: id)
                if scheduler.runningAccountIDs.contains(id) || acc.state == .running
                    || pending.filter({ !$0.isPriority }).count >= 2
                    || pending.contains(where: { $0.targetServerAt == target }) {
                    skipped += 1
                    continue
                }
                if DXScheduler.shared.schedule(accountID: id, product: product) {
                    okCount += 1
                } else {
                    skipped += 1
                }
            }
            if okCount > 0 {
                onScheduled()
                let skipText = skipped > 0 ? " · 跳过 \(skipped) 个（手动定时已满 2 个/同时间已定时/不可用）" : ""
                showToast("已定时：\(DXConfig.formatProductStart(product.startAtMs)) 开抢（提前 \(DXConfig.earlySec) 秒，\(okCount) 个账号）\(skipText)")
            } else {
                showToast("没有可定时账号（未登录 / 正在抢购 / 已有 2 个手动定时 / 该时间已定时）")
            }
        }
    }

    private func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toast == text { toast = "" }
        }
    }
}

// MARK: - 商品行

private struct ProductRow: View {
    let product: Product
    let nowServerMs: Int64
    let scheduledText: String?
    let onRun: () -> Void
    let onSchedule: () -> Void

    private var stockText: String {
        if !product.isRemain || product.remainCount == 0 { return "已抢完" }
        if product.remainCount >= 0 && product.taskCount >= 0 {
            return "库存 \(product.remainCount)/\(product.taskCount) 份"
        }
        if product.taskCount >= 0 { return "限量 \(product.taskCount) 份" }
        return "库存待更新"
    }

    private func startText(nowServerMs: Int64) -> String {
        if product.startAtMs <= 0 { return "开抢时间待定" }
        let left = product.startAtMs - nowServerMs
        let day = DXConfig.formatProductStart(product.startAtMs)
        if left <= 0 { return "\(day) 已开抢" }
        if left <= 60_000 { return "\(day) 开抢 · 即将开始" }
        return "\(day) 开抢 · 还有 \(DXConfig.countdown(left))"
    }

    private var phaseColor: Color {
        product.isOngoing ? AppTheme.state("success") : AppTheme.state("info")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            RemoteImageView(url: product.imageURL)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(product.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(2)
                HStack(spacing: 5) {
                    Text(product.phaseText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(phaseColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(phaseColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(stockText)
                        .font(.caption)
                        .foregroundStyle((!product.isRemain || product.remainCount == 0) ? AppTheme.state("error") : AppTheme.textSecondary)
                        .lineLimit(1)
                }
                if product.price > 0 {
                    Text(String(format: "原价 ¥%.2f", product.price))
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
                Text(startText(nowServerMs: nowServerMs))
                    .font(.caption)
                    .foregroundStyle(product.startAtMs > 0 && product.startAtMs > nowServerMs ? AppTheme.state("info") : AppTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let scheduledText = scheduledText {
                    Text(scheduledText)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.brand)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 2)
            VStack(spacing: 6) {
                // 即将开始且尚未到点的商品只需要「定时」，不再显示「抢购」
                if product.startAtMs > nowServerMs {
                    Button("定时") { onSchedule() }
                        .buttonStyle(DXOutlineButton(compact: true))
                } else {
                    Button("抢购") { onRun() }
                        .buttonStyle(DXPrimaryButton(compact: true))
                    Button("定时") { onSchedule() }
                        .buttonStyle(DXOutlineButton(compact: true))
                }
            }
        }
        .padding(11)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - 选择账号

/// 单个账号对当前商品的可见性检测状态
private enum AccountCheckState: Equatable {
    case checking
    case visible
    case restricted
    case invalidSession
    case unknown
}

private struct AccountChooserSheet: View {
    let product: Product
    let action: ProductAction
    let accounts: [Account]
    let store: DXStore
    let onPick: ([UUID]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checks: [UUID: AccountCheckState] = [:]
    @State private var checkingAll = false

    private var scheduler: DXScheduler { DXScheduler.shared }

    private func pendingJobs(_ acc: Account) -> [ScheduledJob] {
        store.jobs(for: acc.id)
    }

    private func sameTimeScheduled(_ acc: Account) -> Bool {
        let target = product.startAtMs - DXConfig.earlyMs
        return pendingJobs(acc).contains { $0.targetServerAt == target }
    }

    /// 是否可参与本次操作（手动定时允许已有 1 个的账号再加，最多 2 个且同一时间不能重复；关键词优先定时不计入）
    private func canAddSchedule(_ acc: Account) -> Bool {
        pendingJobs(acc).filter { !$0.isPriority }.count < 2 && !sameTimeScheduled(acc)
    }

    private var eligible: [Account] {
        accounts.filter { acc in
            guard acc.hasSession, store.grabLimit(accountID: acc.id) == nil else { return false }
            let running = scheduler.runningAccountIDs.contains(acc.id) || acc.state == .running
            if action == .schedule {
                return !running && canAddSchedule(acc)
            }
            return !acc.state.isActive && !running
        }
    }

    private var visibleAccounts: [Account] {
        eligible.filter { checks[$0.id] == .visible }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(product.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(2)
                        let timeText = product.startAtMs > 0 ? "\(DXConfig.formatProductStart(product.startAtMs)) 开抢" : "开抢时间待定"
                        Text("\(product.phaseText) · \(timeText) · 操作：\(action.title)")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }

                Section {
                    HStack(alignment: .top, spacing: 8) {
                        if checkingAll {
                            ProgressView().controlSize(.small)
                        }
                        Text(checkingAll
                             ? "正在带入各账号 Cookie 检测能否看到此商品…"
                             : "站点会按账号 Cookie 过滤商品：看不到的商品该账号也抢不了，已自动筛掉受限账号。")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if !eligible.isEmpty {
                            Button("重新检测") { Task { await runChecks(force: true) } }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.brand)
                                .buttonStyle(.plain)
                                .disabled(checkingAll)
                        }
                    }
                    if visibleAccounts.count > 1 {
                        Button("全部可抢账号一起\(action.verb)（\(visibleAccounts.count) 个）") {
                            onPick(visibleAccounts.map { $0.id })
                            dismiss()
                        }
                        .foregroundStyle(AppTheme.brand)
                    }
                }

                Section("选择账号") {
                    if accounts.isEmpty {
                        Text("暂无账号，请先回首页添加账号")
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    ForEach(accounts) { acc in
                        accountRow(acc)
                    }
                }
            }
            .navigationTitle("选择账号 · \(action.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await runChecks(force: false) }
    }

    private func stateFor(_ acc: Account) -> AccountCheckState? {
        guard acc.hasSession, store.grabLimit(accountID: acc.id) == nil else { return nil }
        let running = scheduler.runningAccountIDs.contains(acc.id) || acc.state == .running
        if action == .runNow && (acc.state.isActive || running) { return nil }
        if action == .schedule && running { return nil }
        return checks[acc.id] ?? .checking
    }

    private func rowEnabled(_ acc: Account) -> Bool {
        guard acc.hasSession, store.grabLimit(accountID: acc.id) == nil else { return false }
        let running = scheduler.runningAccountIDs.contains(acc.id) || acc.state == .running
        if action == .schedule {
            guard !running, canAddSchedule(acc) else { return false }
        } else {
            guard !acc.state.isActive, !running else { return false }
        }
        return stateFor(acc) == .visible
    }

    private func accountRow(_ acc: Account) -> some View {
        let st = stateFor(acc)
        let limit = store.grabLimit(accountID: acc.id)
        return Button {
            onPick([acc.id])
            dismiss()
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.displayName(acc))
                        .foregroundStyle(AppTheme.textPrimary)
                    if let limit = limit {
                        Text("近30天抢购已达上限，\(limit.untilDateText) 前不参与抢购")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.state("error"))
                    } else if let st = st {
                        switch st {
                        case .restricted:
                            Text("该账号看不到此商品（站点限制），不可\(action.verb)")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.state("error"))
                        case .invalidSession:
                            Text("登录已过期，请返回首页重新登陆")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.state("error"))
                        case .unknown:
                            Text("检测失败，点「重新检测」重试")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.state("warn"))
                        case .checking, .visible:
                            EmptyView()
                        }
                    }
                }
                Spacer(minLength: 4)
                if limit != nil {
                    Text("抢购受限")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("error"))
                } else {
                    statusView(acc: acc, st: st)
                }
            }
            .contentShape(Rectangle())
        }
        .disabled(!rowEnabled(acc))
    }

    @ViewBuilder
    private func statusView(acc: Account, st: AccountCheckState?) -> some View {
        let running = scheduler.runningAccountIDs.contains(acc.id) || acc.state == .running
        let pending = pendingJobs(acc)
        let manualCount = pending.filter { !$0.isPriority }.count
        if running {
            Text("抢购中")
                .font(.caption)
                .foregroundStyle(AppTheme.state("warn"))
        } else if !acc.hasSession {
            Text("未登录")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
        } else if action == .schedule && sameTimeScheduled(acc) {
            Text("该时间已定时")
                .font(.caption)
                .foregroundStyle(AppTheme.state("info"))
        } else if action == .schedule && manualCount >= 2 {
            Text("手动定时 2/2（已满）")
                .font(.caption)
                .foregroundStyle(AppTheme.state("info"))
        } else {
            switch st ?? .checking {
            case .checking:
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("检测中…")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textHint)
                }
            case .visible:
                if action == .schedule && manualCount > 0 {
                    Label("可再加定时 \(manualCount)/2", systemImage: "clock.badge.checkmark")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("info"))
                } else {
                    Label("可抢", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("success"))
                }
            case .restricted:
                Text("不可抢 · 账号受限")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
            case .invalidSession:
                Text("登录已过期")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
            case .unknown:
                Text("检测失败")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("warn"))
            }
        }
    }

    /// 并发检测每个可用账号能否看到该商品（带各自 Cookie 查 /pa/index）
    private func runChecks(force: Bool) async {
        guard !checkingAll else { return }
        let targets = eligible.filter { force || checks[$0.id] == nil || checks[$0.id] == .unknown }
        guard !targets.isEmpty else { return }
        checkingAll = true
        for acc in targets { checks[acc.id] = .checking }
        let product = self.product
        await withTaskGroup(of: (UUID, AccountCheckState).self) { group in
            for acc in targets {
                let session = acc.session
                group.addTask {
                    let res = await DXAPI.checkProductVisibility(session: session,
                                                                 productID: product.tId,
                                                                 title: product.title,
                                                                 sellType: product.sellType)
                    switch res {
                    case .visible: return (acc.id, AccountCheckState.visible)
                    case .restricted: return (acc.id, .restricted)
                    case .invalidSession: return (acc.id, .invalidSession)
                    case .unknown: return (acc.id, .unknown)
                    }
                }
            }
            for await (id, st) in group {
                checks[id] = st
            }
        }
        checkingAll = false
    }
}

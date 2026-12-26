import SwiftUI

/// 石榴模块路由
enum SLRoute: Hashable {
    case zeroList
    case seckill
    case trialList
    case search
    case pending(accountID: UUID?, kind: String, orderId: String)
    /// 批量试用申请入口（首页状态卡「批量申请」按钮）
    case slBatchApply
}

/// 石榴商品图：使用 16惠选 的 Referer / Origin / UA 绕过图床防盗链（复用共享图片加载缓存）
struct SLImageView: View {
    let url: URL?
    var maxPixelSize: CGFloat = 240

    var body: some View {
        RemoteImageView(url: url, referer: SLConfig.referer, origin: SLConfig.origin,
                        userAgent: SLConfig.userAgent, maxPixelSize: maxPixelSize)
    }
}

/// 底部标签「石榴惠选」首页：独立模块（账号 / 0元抢购预约 / 试用定时 / 日志），与大熊模块完全分开
struct SLHomeView: View {
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared
    @AppStorage("sl_accounts_collapsed") private var accountsCollapsed = false
    @State private var path: [SLRoute] = []
    @State private var showAddSheet = false
    @State private var editingAccount: SLAccount?
    @State private var logExpanded = true
    @State private var grabExpanded = true
    @State private var trialExpanded = true
    @State private var nicknamesRefreshed = false
    @State private var showDisclaimer = false
    @State private var showOffsetSheet = false
    @State private var showTrialTimeSheet = false
    @State private var showCancelSheet = false
    @State private var toast = ""
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    statusCard
                    let slSections = ["accounts", "grab", "trial", "log"]
                    let slAvailable = ["accounts"]
                        + (!store.grabTasks.isEmpty ? ["grab"] : [])
                        + (!store.trialJobs.isEmpty ? ["trial"] : [])
                        + ["log"]
                    DXReorderableStack(page: "sl_home", allIDs: slSections, available: slAvailable) { key in
                        switch key {
                        case "accounts": accountsSection
                        case "grab": grabSection
                        case "trial": trialSection
                        default: logPanel
                        }
                    }
                    disclaimerButton
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle("石榴惠选")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: SLRoute.self) { route in
                switch route {
                case .zeroList:
                    SLZeroListView()
                case .seckill:
                    SLSeckillListView()
                case .trialList:
                    SLTrialListView()
                case .search:
                    SLSearchView()
                case .pending(let accountID, let kind, let orderId):
                    SLPendingWebView(accountID: accountID, kind: kind, orderId: orderId)
                case .slBatchApply:
                    SLBatchApplyView()
                }
            }
            .sheet(isPresented: $showAddSheet) {
                SLAccountSheet(editing: nil)
            }
            .sheet(item: $editingAccount) { acc in
                SLAccountSheet(editing: acc)
            }
            .sheet(isPresented: $showOffsetSheet) {
                SLGrabOffsetSheet()
            }
            .sheet(isPresented: $showTrialTimeSheet) {
                SLTrialTimeSheet()
            }
            .sheet(isPresented: $showCancelSheet) {
                SLCancelScheduleSheet()
            }
            .sheet(isPresented: $showDisclaimer) {
                disclaimerSheet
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
            .onAppear {
                scheduler.bootstrap()
                handlePendingTarget()
                refreshMissingNicknames()
            }
            .onReceive(NotificationCenter.default.publisher(for: .slOpenTarget)) { _ in
                handlePendingTarget()
            }
        }
    }

    // MARK: - 状态卡

    private var statusCard: some View {
        // 倒计时放进 TimelineView，避免每 0.5 秒重算整个首页 body
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            statusCardContent(now: DXClock.nowServerMs())
        }
    }

    private func statusCardContent(now: Int64) -> some View {
        let running = scheduler.runningActivityIDs.count
        let applying = scheduler.applyingProductIDs.count
        let grabWaiting = store.grabTasks.count
        let trialWaiting = store.trialJobs.count
        let next: Int64? = (store.grabTasks.map { $0.targetAt } + store.trialJobs.map { $0.targetAt })
            .filter { $0 > now }
            .min()
        let title: String = {
            if running > 0 && applying > 0 { return "0元抢购中 \(running) 个 · 试用申请中 \(applying) 个" }
            if running > 0 { return "0元抢购进行中（\(running) 个商品）" }
            if applying > 0 { return "试用申请中（\(applying) 个商品）" }
            if grabWaiting > 0 || trialWaiting > 0 { return "定时等待中（0元 \(grabWaiting) · 试用 \(trialWaiting)）" }
            return "空闲中"
        }()
        let subtitle: String = {
            if let n = next {
                return "下一次启动：\(SLConfig.clock(n)) · 还有 \(SLConfig.countdown(n - now))"
            }
            return "添加石榴账号，浏览 0 元抢购与试用商品"
        }()
        let dotColor: Color = {
            if running > 0 || applying > 0 { return AppTheme.state("running") }
            if grabWaiting > 0 || trialWaiting > 0 { return AppTheme.state("info") }
            return AppTheme.state("idle")
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 4)
                if grabWaiting > 0 || trialWaiting > 0 {
                    Button {
                        showCancelSheet = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                            Text("取消定时")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(AppTheme.state("error"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AppTheme.state("error").opacity(0.12))
                        .clipShape(Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 8) {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 4)
                Button {
                    path.append(.slBatchApply)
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
            Divider()
                .overlay(AppTheme.inputStroke)
            HStack(spacing: 0) {
                statusEntry(icon: "gift.fill", title: "试用专区") { path.append(.trialList) }
                Divider().frame(height: 14)
                statusEntry(icon: "bolt.fill", title: "抢购秒杀") { path.append(.seckill) }
                Divider().frame(height: 14)
                statusEntry(icon: "magnifyingglass", title: "搜索") { path.append(.search) }
                Divider().frame(height: 14)
                statusEntry(icon: "cart.fill", title: "0元抢购") { path.append(.zeroList) }
            }
        }
        .dxCard()
    }

    private func statusEntry(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(AppTheme.brand)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyAccountsCard: some View {
        Text("暂无账号，点击「+ 添加账号」创建")
            .font(.subheadline)
            .foregroundStyle(AppTheme.textHint)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 30)
            .dxCard()
    }

    // MARK: - 账号列表（可整体折叠，折叠后显示汇总）

    private var accountsSummary: (scheduled: Int, idle: Int, nextAt: Int64?) {
        let now = DXClock.nowServerMs()
        var ids = Set<UUID>()
        var next: Int64?
        for t in store.grabTasks where t.targetAt > now {
            for id in t.accountIDs { ids.insert(id) }
            if next == nil || t.targetAt < next! { next = t.targetAt }
        }
        for j in store.trialJobs where j.targetAt > now {
            for id in j.accountIDs { ids.insert(id) }
            if next == nil || j.targetAt < next! { next = j.targetAt }
        }
        let valid = Set(store.accounts.filter { $0.isReady }.map { $0.id })
        let scheduled = ids.intersection(valid).count
        return (scheduled, max(0, valid.count - scheduled), next)
    }

    private var accountsSection: some View {
        let s = accountsSummary
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { accountsCollapsed.toggle() }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: accountsCollapsed ? "chevron.right" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(AppTheme.textHint)
                            Text("已登录 \(store.accounts.filter { $0.isReady }.count) 个账号")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("定时中 \(s.scheduled)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(s.scheduled > 0 ? AppTheme.state("info") : AppTheme.textSecondary)
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textHint)
                            Text("空闲 \(s.idle)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                            if let next = s.nextAt {
                                Text("最近定时 \(SLConfig.clock(next))")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.state("info"))
                            } else {
                                Text("暂无定时任务")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.textHint)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .contentShape(Rectangle())
                    .dxSortableHeader()
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                Button("+ 添加账号") { showAddSheet = true }
                    .buttonStyle(DXPrimaryButton(compact: true))
            }
            .dxCard()

            if !accountsCollapsed {
                if store.accounts.isEmpty {
                    emptyAccountsCard
                } else {
                    ForEach(store.accounts) { acc in
                        SLAccountRow(
                            account: acc,
                            displayName: store.displayName(acc),
                            onEdit: { editingAccount = store.account(acc.id) },
                            onMine: { path.append(.pending(accountID: acc.id, kind: "mine", orderId: "")) },
                            onOrders: { path.append(.pending(accountID: acc.id, kind: "order", orderId: "")) },
                            onOpenZero: { path.append(.zeroList) },
                            onDelete: { store.deleteAccount(acc.id) }
                        )
                    }
                }
            }
        }
    }

    // MARK: - 0元抢购预约列表

    private var grabSection: some View {
        let tasks = store.grabTasks.sorted { $0.targetAt < $1.targetAt }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { grabExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("0元抢购预约（\(tasks.count)）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Image(systemName: grabExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.textHint)
                    }
                    .contentShape(Rectangle())
                    .dxSortableHeader()
                }
                .buttonStyle(.plain)
                Spacer()
                Button("整点后 \(store.grabOffsetSec) 秒 ⚙") { showOffsetSheet = true }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
            }
            if grabExpanded {
                ForEach(tasks) { task in
                    SLGrabTaskRow(task: task) {
                        scheduler.cancelGrab(task.activityId)
                        showToast("已取消预约：\(task.displayTitle)")
                    }
                }
            }
        }
        .dxCard()
    }

    // MARK: - 试用定时列表

    private var trialSection: some View {
        let jobs = store.trialJobs.sorted { $0.targetAt < $1.targetAt }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { trialExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("试用定时申请（\(jobs.count)）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Image(systemName: trialExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.textHint)
                    }
                    .contentShape(Rectangle())
                    .dxSortableHeader()
                }
                .buttonStyle(.plain)
                Spacer()
                Button("定时 \(store.trialTimeText) ⚙") { showTrialTimeSheet = true }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
            }
            if trialExpanded {
                ForEach(jobs) { job in
                    SLTrialJobRow(job: job) {
                        scheduler.cancelTrialJob(job.activityId)
                        showToast("已取消定时：\(job.displayTitle)")
                    }
                }
            }
        }
        .dxCard()
    }

    // MARK: - 日志

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(logExpanded ? "运行日志 ▾" : "运行日志 ▴") {
                    withAnimation { logExpanded.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Button("清空") { store.clearLogs() }
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
            .dxSortableHeader()
            if logExpanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if store.logs.isEmpty {
                                Text("暂无日志。添加石榴账号后，可在「试用」或「0元抢购」中申请 / 预约商品。")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textHint)
                            } else {
                                ForEach(store.logs) { line in
                                    Text("\(line.stamp) [\(line.account)] \(line.text)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(AppTheme.logText)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(line.id)
                                }
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: 220)
                    .background(AppTheme.logBG)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .defaultScrollAnchor(.bottom)
                    .onAppear {
                        guard let last = store.logs.last else { return }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            withAnimation(.none) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: store.logs.last?.id) { _, _ in
                        if let last = store.logs.last {
                            withAnimation(.none) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .dxCard()
    }

    private var disclaimerButton: some View {
        Button {
            showDisclaimer = true
        } label: {
            Text("免责声明 ›")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.bottom, 8)
    }

    private var disclaimerSheet: some View {
        NavigationStack {
            ScrollView {
                Text("免责声明：本软件仅供个人学习与技术研究使用，请勿用于任何商业或非法用途。使用本软件所产生的一切后果由使用者自行承担，开发者不承担任何责任。请遵守相关法律法规及平台服务条款，因违规使用造成的损失与纠纷均与开发者无关。")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding()
            }
            .navigationTitle("免责声明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { showDisclaimer = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 工具

    private func handlePendingTarget() {
        guard let t = SLPendingRouter.shared.consume() else { return }
        if t.kind == "mine" {
            path.append(.pending(accountID: t.accountID, kind: "mine", orderId: ""))
        } else if t.kind == "sl_grab_success" || t.kind == "sl_pending" {
            path.append(.pending(accountID: t.accountID, kind: "buying", orderId: t.orderId))
        } else {
            path.append(.pending(accountID: t.accountID, kind: "order", orderId: ""))
        }
    }

    /// 旧数据里没有昵称的账号，补拉一次站点昵称，直接显示登录时的昵称而不是「账号N」
    private func refreshMissingNicknames() {
        guard !nicknamesRefreshed else { return }
        nicknamesRefreshed = true
        let targets = store.accounts.filter {
            $0.isReady && $0.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !targets.isEmpty else { return }
        Task { @MainActor in
            for acc in targets {
                let info = await SLAPI.fetchUserInfo(session: acc.session)
                guard info.ok else { continue }
                guard var latest = store.account(acc.id) else { continue }
                var changed = false
                if !info.name.isEmpty && latest.nickname != info.name {
                    latest.nickname = info.name
                    changed = true
                }
                if info.userId > 0 && latest.serverId != info.userId {
                    latest.serverId = info.userId
                    changed = true
                }
                if changed {
                    store.updateAccount(latest)
                    store.log(store.displayName(latest), "已同步站点昵称")
                }
            }
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation { toast = text }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { toast = "" }
        }
    }
}

// MARK: - 账号卡片

struct SLAccountRow: View {
    let account: SLAccount
    let displayName: String
    var onEdit: () -> Void
    var onMine: () -> Void
    var onOrders: () -> Void
    var onOpenZero: () -> Void
    var onDelete: () -> Void

    @Bindable private var store = SLStore.shared
    @State private var collapsed: Bool
    @State private var confirmDelete = false

    init(account: SLAccount,
         displayName: String,
         onEdit: @escaping () -> Void,
         onMine: @escaping () -> Void,
         onOrders: @escaping () -> Void,
         onOpenZero: @escaping () -> Void,
         onDelete: @escaping () -> Void) {
        self.account = account
        self.displayName = displayName
        self.onEdit = onEdit
        self.onMine = onMine
        self.onOrders = onOrders
        self.onOpenZero = onOpenZero
        self.onDelete = onDelete
        _collapsed = State(initialValue: UserDefaults.standard.bool(forKey: "sl_collapsed_\(account.id.uuidString)"))
    }

    private var now: Int64 { DXClock.nowServerMs() }

    private var nextTask: (targetAt: Int64, title: String)? {
        let current = now
        var best: (Int64, String)?
        for t in store.grabTasks where t.accountIDs.contains(account.id) && t.targetAt > current {
            if best == nil || t.targetAt < best!.0 { best = (t.targetAt, t.displayTitle) }
        }
        for j in store.trialJobs where j.accountIDs.contains(account.id) && j.targetAt > current {
            if best == nil || j.targetAt < best!.0 { best = (j.targetAt, j.displayTitle) }
        }
        guard let b = best else { return nil }
        return (targetAt: b.0, title: b.1)
    }

    private var isActive: Bool { nextTask != nil }

    private var stateText: String {
        if let t = nextTask { return "定时中 \(SLConfig.clock(t.targetAt))" }
        if account.isReady { return "空闲" }
        return account.statusText
    }

    private var stateColorName: String {
        if isActive { return "info" }
        if account.isReady { return "idle" }
        return "warn"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if !collapsed {
                contentRows
            }
        }
        .dxCard()
        .confirmationDialog("删除该石榴账号？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) { onDelete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("同时会把它从 0 元抢购预约与试用定时任务中移除，不影响大熊账号。")
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { toggleCollapsed() }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(AppTheme.state(stateColorName))
                        .frame(width: 8, height: 8)
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    Text(account.hasSession ? "已登录" : "未登录")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(account.hasSession ? AppTheme.state("success") : AppTheme.state("warn"))
                    Text(stateText)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.state(stateColorName))
                        .lineLimit(1)
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 2)
            Button("我的 ›") { onMine() }
                .font(.caption.weight(.medium))
                .foregroundStyle(account.isReady ? AppTheme.brand : AppTheme.textHint)
                .buttonStyle(.plain)
                .disabled(!account.isReady)
            Button("领取 ›") { onOrders() }
                .font(.caption.weight(.medium))
                .foregroundStyle(account.isReady ? AppTheme.brand : AppTheme.textHint)
                .buttonStyle(.plain)
                .disabled(!account.isReady)
            Button {
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
            }
            .buttonStyle(.plain)
            .disabled(isActive)
        }
    }

    private var contentRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 账号信息、编辑 与 大熊模块的商品ID、登陆 同排布局
            HStack(spacing: 6) {
                Text(accountInfo.isEmpty ? "未填写账号信息" : accountInfo)
                    .font(.subheadline)
                    .foregroundStyle(accountInfo.isEmpty ? AppTheme.textHint : AppTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 34)
                    .background(AppTheme.inputBG)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(AppTheme.inputStroke, lineWidth: 1)
                    }
                Button("编辑") { onEdit() }
                    .buttonStyle(DXOutlineButton(compact: true))
                Spacer(minLength: 0)
            }

            if let t = nextTask {
                let left = t.targetAt - now
                Text(left > 0 ? "还有 \(SLConfig.countdown(left)) · \(t.title)" : "即将开始…")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("info"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else if account.isReady {
                Button("点此去 0元抢购 / 试用 选择商品") { onOpenZero() }
                    .font(.caption)
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
            } else {
                Button("点此完善账号信息（登录 / Cookie）") { onEdit() }
                    .font(.caption)
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
            }
        }
    }

    private var accountInfo: String {
        var parts: [String] = []
        if account.serverId > 0 { parts.append("ID \(account.serverId)") }
        if !account.phone.isEmpty { parts.append(Self.maskPhone(account.phone)) }
        let nick = account.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty && nick != displayName { parts.append(nick) }
        return parts.joined(separator: " · ")
    }

    private static func maskPhone(_ phone: String) -> String {
        guard phone.count >= 7 else { return phone }
        return String(phone.prefix(3)) + "****" + String(phone.suffix(4))
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "sl_collapsed_\(account.id.uuidString)")
    }
}

// MARK: - 任务行

struct SLGrabTaskRow: View {
    let task: SLGrabTask
    let onCancel: () -> Void
    @Bindable private var store = SLStore.shared

    private var names: String {
        let list = task.accountIDs.map { store.displayName(id: $0) }
        return list.isEmpty ? "全部就绪账号" : list.joined(separator: "、")
    }

    var body: some View {
        HStack(spacing: 10) {
            SLImageView(url: SLConfig.imageURL(task.img))
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(task.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let remain = task.targetAt - DXClock.nowServerMs()
                    Text(remain > 0 ? "还有 \(SLConfig.countdown(remain)) · \(SLConfig.fullDateTime(task.targetAt)) 发起" : "即将执行…")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("info"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text("整点后 \(task.offsetSec) 秒 · \(names)")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("取消") { onCancel() }
                .buttonStyle(DXSecondaryButton(compact: true))
        }
        .padding(10)
        .background(AppTheme.logBG)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct SLTrialJobRow: View {
    let job: SLTrialJob
    let onCancel: () -> Void
    @Bindable private var store = SLStore.shared

    private var names: String {
        let list = job.accountIDs.map { store.displayName(id: $0) }
        return list.isEmpty ? "无账号" : list.joined(separator: "、")
    }

    var body: some View {
        HStack(spacing: 10) {
            SLImageView(url: SLConfig.imageURL(job.img))
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(job.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let remain = job.targetAt - DXClock.nowServerMs()
                    Text(remain > 0 ? "⏰ 还有 \(SLConfig.countdown(remain)) · \(SLConfig.fullDateTime(job.targetAt)) 自动申请" : "⏰ 即将申请…")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("info"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(names + (job.lastMsg.isEmpty ? "" : " · \(job.lastMsg)"))
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("取消") { onCancel() }
                .buttonStyle(DXSecondaryButton(compact: true))
        }
        .padding(10)
        .background(AppTheme.logBG)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 抢购偏移设置

struct SLGrabOffsetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = SLStore.shared
    @State private var value: Int = SLConfig.defaultGrabOffsetSec

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("整点后第几秒发起 0 元抢购")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("石榴站点在整点后 15~17 秒左右放库存，默认整点后 \(SLConfig.defaultGrabOffsetSec) 秒发起。到点前 9 秒会先预热一次请求消耗冷却，再按此偏移准点抢购。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 10) {
                    HStack {
                        Text("当前设置")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                        Spacer()
                        Text("整点后 \(value) 秒")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(AppTheme.brand)
                            .monospacedDigit()
                    }
                    Stepper(value: $value, in: 0...60) {
                        Text("调整秒数（0-60）")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    HStack(spacing: 8) {
                        ForEach([15, 16, 17, 18, 20], id: \.self) { s in
                            if value == s {
                                Button("\(s)") { value = s }
                                    .buttonStyle(DXPrimaryButton(compact: true))
                            } else {
                                Button("\(s)") { value = s }
                                    .buttonStyle(DXOutlineButton(compact: true))
                            }
                        }
                    }
                }
                .dxCard()
                Text("新偏移只影响之后新预约的任务，已预约任务请在列表中取消后重新预约。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                Spacer()
            }
            .padding()
            .background(AppTheme.bg)
            .navigationTitle("抢购偏移设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.setGrabOffset(value)
                        store.log("设置", "0元抢购发起偏移已设为整点后 \(store.grabOffsetSec) 秒")
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { value = store.grabOffsetSec }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 试用定时申请时间设置

struct SLTrialTimeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = SLStore.shared
    @State private var custom: Bool = false
    @State private var hour: Int = 0
    @State private var minute: Int = 1
    @State private var second: Int = 0

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("设置试用定时申请时间")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("默认跟随站点提示，在下一个 00:01:00（或提示的 X 点 01 分）自动重试申请。开启后可固定为每天指定时刻，精确到秒（北京时间）。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 12) {
                    Toggle(isOn: $custom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("固定每天指定时间")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textPrimary)
                            Text(custom
                                 ? "当前设定：每天 \(SLConfig.trialTimeText(hour: hour, minute: minute, second: second))"
                                 : "当前：跟随接口提示（默认 00:01:00）")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textHint)
                        }
                    }
                    .tint(AppTheme.brand)

                    if custom {
                        HStack(spacing: 6) {
                            timePicker(title: "时", range: 0..<24, value: $hour)
                            Text(":")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(AppTheme.brand)
                            timePicker(title: "分", range: 0..<60, value: $minute)
                            Text(":")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(AppTheme.brand)
                            timePicker(title: "秒", range: 0..<60, value: $second)
                        }
                        .padding(10)
                        .background(AppTheme.logBG)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .dxCard()

                Text("保存后，等待中的试用定时申请会立即调整到新设定的下一个时间点。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                Spacer()
            }
            .padding()
            .background(AppTheme.bg)
            .navigationTitle("定时申请时间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.setTrialApplyTime(custom: custom, hour: hour, minute: minute, second: second)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                custom = store.trialApplyCustom
                hour = store.trialApplyHour
                minute = store.trialApplyMinute
                second = store.trialApplySecond
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func timePicker(title: String, range: Range<Int>, value: Binding<Int>) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
            Picker(title, selection: value) {
                ForEach(range, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 90)
            .compositingGroup()
        }
    }
}

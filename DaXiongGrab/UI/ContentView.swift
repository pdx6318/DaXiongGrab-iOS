import SwiftUI

private struct H5Target: Identifiable, Hashable {
    let id = UUID()
    let account: Account
    let kind: H5Kind

    static func == (lhs: H5Target, rhs: H5Target) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct ProductTarget: Identifiable, Hashable {
    let id = UUID()
    let accountID: UUID?
    var filter: ProductFilter = .upcoming
    var focusSearch: Bool = false

    static func == (lhs: ProductTarget, rhs: ProductTarget) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct ContentView: View {
    @Bindable private var store = DXStore.shared
    @AppStorage("dx_accounts_collapsed") private var accountsCollapsed = false
    @State private var h5Target: H5Target?
    @State private var productTarget: ProductTarget?
    @State private var showAddAccount = false
    @State private var editingAccount: Account?
    @State private var logExpanded = true
    @State private var showDisclaimer = false
    @State private var resultNotice: DXResultNotice?
    @State private var toastText = ""
    @State private var checkingScheduleFor: UUID?
    @State private var showCancelSheet = false

    private var scheduler: DXScheduler { DXScheduler.shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    statusCard
                    DXReorderableStack(page: "dx_home", allIDs: ["accounts", "log"]) { key in
                        if key == "accounts" { accountsSection } else { logPanel }
                    }

                    Button {
                        showDisclaimer = true
                } label: {
                    HStack(spacing: 12) {
                        Text("v\(DXAppInfo.version) (\(DXAppInfo.build))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(AppTheme.textHint)
                        Text("免责声明 ›")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                    }
                }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 8)
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle("淘大熊")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $h5Target) { target in
                H5CenterView(account: target.account, kind: target.kind)
            }
            .navigationDestination(item: $productTarget) { target in
                ProductListView(targetAccountID: target.accountID,
                                initialFilter: target.filter,
                                autoFocusSearch: target.focusSearch,
                                onScheduled: {})
            }
            .sheet(isPresented: $showAddAccount) {
                DXAccountSheet(editing: nil)
            }
            .sheet(item: $editingAccount) { acc in
                DXAccountSheet(editing: acc)
            }
            .sheet(isPresented: $showCancelSheet) {
                DXCancelScheduleSheet()
            }
            .sheet(isPresented: $showDisclaimer) {
                NavigationStack {
                    ScrollView {
                        Text(disclaimerText)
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
            .onReceive(NotificationCenter.default.publisher(for: .dxOpenTaskCenter)) { output in
                if let id = output.object as? UUID, let account = store.account(id) {
                    h5Target = H5Target(account: account, kind: .task)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .dxResultNotice)) { output in
                if let notice = output.object as? DXResultNotice {
                    resultNotice = notice
                }
            }
            .alert(item: $resultNotice) { notice in
                if notice.isSuccess {
                    return Alert(
                        title: Text(notice.title),
                        message: Text(notice.body),
                        primaryButton: .default(Text("去任务中心")) {
                            if let account = store.account(notice.accountID) {
                                h5Target = H5Target(account: account, kind: .task)
                            }
                        },
                        secondaryButton: .cancel(Text("知道了"))
                    )
                }
                return Alert(title: Text(notice.title), message: Text(notice.body),
                             dismissButton: .default(Text("知道了")))
            }
            .overlay(alignment: .bottom) {
                if !toastText.isEmpty {
                    Text(toastText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(AppTheme.brand)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 20)
                        .transition(.opacity)
                }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if toastText == text { withAnimation { toastText = "" } }
        }
    }

    private var statusCard: some View {
        // 倒计时放进 TimelineView，避免每 0.5 秒重算整个大熊首页 body
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            statusCardContent(now: DXClock.nowServerMs())
        }
    }

    private func statusCardContent(now: Int64) -> some View {
        let running = scheduler.runningAccountIDs.count
        let waiting = scheduler.waitingJobCount
        let next = store.jobs.map { $0.targetServerAt }.filter { $0 > now }.min()
        let title: String = {
            if running > 0 && waiting > 0 { return "抢购中 \(running) 个 · 定时等待 \(waiting) 个" }
            if running > 0 { return "抢购任务进行中（\(running) 个账号）" }
            if waiting > 0 { return "定时等待中（\(waiting) 个任务）" }
            return "空闲中"
        }()
        let subtitle: String = {
            if let next = next, next > now {
                return "下一次启动：\(DXConfig.formatClock(next)) · 还有 \(DXConfig.countdown(next - now))"
            }
            if running > 0 { return "5 并发持续请求，抢购时长固定 8 秒" }
            return "填写商品 ID，登录获取 Cookie 后即可开始"
        }()
        // 顶部状态 + 底部标签入口（搜索 / 0元购预告）均匀分布
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(running > 0 ? AppTheme.state("running") : (waiting > 0 ? AppTheme.state("info") : AppTheme.state("idle")))
                    .frame(width: 9, height: 9)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if waiting > 0 || !store.jobs.isEmpty {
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
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Divider()
                .overlay(AppTheme.inputStroke)
            HStack(spacing: 0) {
                statusEntry(icon: "magnifyingglass", title: "搜索") {
                    productTarget = ProductTarget(accountID: nil, filter: .all, focusSearch: true)
                }
                Divider().frame(height: 14)
                statusEntry(icon: "calendar.badge.clock", title: "0元购预告") {
                    productTarget = ProductTarget(accountID: nil)
                }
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

    private var accountsSummary: (scheduled: Int, idle: Int, nextAt: Int64?) {
        let now = DXClock.nowServerMs()
        let logged = store.accounts.filter { $0.hasSession }
        var scheduled = 0
        for acc in logged {
            if store.grabLimit(accountID: acc.id) != nil { continue }
            if scheduler.runningAccountIDs.contains(acc.id) || scheduler.waitingAccountIDs.contains(acc.id) {
                scheduled += 1
                continue
            }
            if acc.state == .scheduled || acc.state == .waiting || acc.state == .running {
                scheduled += 1
                continue
            }
            if let job = store.job(for: acc.id), job.targetServerAt > now {
                scheduled += 1
            }
        }
        let next = store.jobs.map { $0.targetServerAt }.filter { $0 > now }.min()
        return (scheduled, max(0, logged.count - scheduled), next)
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
                            Text("已登录 \(store.accounts.filter { $0.hasSession }.count) 个账号")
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
                                Text("最近定时 \(DXConfig.formatClock(next))")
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
                Button("+ 添加账号") {
                    showAddAccount = true
                }
                .buttonStyle(DXPrimaryButton(compact: true))
            }
            .dxCard()

            if !accountsCollapsed {
                if store.accounts.isEmpty {
                    Text("暂无账号，点击「+ 添加账号」创建")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textHint)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 30)
                        .dxCard()
                } else {
                    ForEach(store.accounts) { account in
                        AccountCardView(
                            account: account,
                            displayName: store.displayName(account),
                            onEdit: { editingAccount = store.account(account.id) },
                            onRun: { scheduler.runNow(accountID: account.id) },
                            onStop: { scheduler.stop(accountID: account.id) },
                            onSchedule: {
                                // 定时前先用该账号 Cookie 校验它能不能看到已选商品（站点按账号过滤商品）
                                guard checkingScheduleFor == nil else { return }
                                checkingScheduleFor = account.id
                                Task { @MainActor in
                                    let result = await scheduler.scheduleSelectedChecked(accountID: account.id)
                                    checkingScheduleFor = nil
                                    switch result {
                                    case .needPick:
                                        productTarget = ProductTarget(accountID: account.id)
                                    case .blocked(let msg):
                                        showToast(msg)
                                    case .scheduled, .ignored:
                                        break
                                    }
                                }
                            },
                            onOpenProducts: { productTarget = ProductTarget(accountID: account.id) },
                            onOpenH5: { kind in h5Target = H5Target(account: account, kind: kind) },
                            onDelete: { store.deleteAccount(account.id) }
                        )
                    }
                }
            }
        }
    }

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
                                Text("暂无日志。为账号填写商品 ID 并登录后，点击「运行」或「定时运行」开始。")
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

    private var disclaimerText: String {
        "免责声明：本软件仅供个人学习与技术研究使用，请勿用于任何商业或非法用途。使用本软件所产生的一切后果由使用者自行承担，开发者不承担任何责任。请遵守相关法律法规及平台服务条款，因违规使用造成的损失与纠纷均与开发者无关。"
    }

}

/// 底部标签：淘大熊 + 石榴惠选（独立模块） + 设置（关键词提醒 / PushPlus，两模块共用）
struct RootTabView: View {
    @State private var selectedTab = 0
    @State private var showVPNSwitchedAlert = false
    @Environment(\.scenePhase) private var scenePhase
    @Bindable private var deepLink = DXDeepLinkRouter.shared

    var body: some View {
        TabView(selection: $selectedTab) {
            ContentView()
                .tabItem { Label("淘大熊", systemImage: "flame.fill") }
                .tag(0)
            SLHomeView()
                .tabItem { Label("石榴惠选", systemImage: "bag.fill") }
                .tag(1)
            KeywordAlertView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .tint(AppTheme.brand)
        .onReceive(NotificationCenter.default.publisher(for: .dxOpenAlerts)) { _ in
            selectedTab = 2
        }
        .onReceive(NotificationCenter.default.publisher(for: .slSelectTab)) { _ in
            selectedTab = 1
        }
        .onChange(of: deepLink.keepAliveToken) { _, _ in
            consumeKeepAliveDeepLink()
        }
        .onAppear {
            consumeKeepAliveDeepLink()
            scheduleExternalCloseCheck(delayNs: 1_200_000_000)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                scheduleExternalCloseCheck(delayNs: 900_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: DXVPNTunnelManager.vpnSwitchedToAudioNotification)) { _ in
            showVPNSwitchedAlert = true
        }
        .alert("VPN 通道已关闭，已切换为音频保活", isPresented: $showVPNSwitchedAlert) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("检测到 VPN 通道被系统或其他 VPN 关闭，且没有点击关闭通知，已自动切换为「低音量音频」保活，定时任务会继续运行。\n\n两种保活的区别：\n• 音频保活：App 被上划彻底关闭后会被系统终止，只能在收到提醒通知并点击后补执行；\n• VPN 通道：上划关闭主 App 后仍由系统扩展准点执行定时任务。\n\n如需恢复 VPN 通道：请先关闭其他 VPN，再到「设置 → 后台保活（三选一）」重新打开 VPN 通道开关。")
        }
    }

    @MainActor
    private func consumeKeepAliveDeepLink() {
        guard deepLink.takeKeepAliveTab() else { return }
        selectedTab = 2
    }

    /// 手动打开 App / 回到前台后稍等片刻再检查：给「点击通知」的深链留出处理时间
    private func scheduleExternalCloseCheck(delayNs: UInt64) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNs)
            guard scenePhase == .active else { return }
            await DXVPNTunnelManager.shared.handleExternalCloseOnForeground()
        }
    }
}


// MARK: - 取消定时（大熊）

private struct DXJobGroup: Identifiable {
    let account: Account
    let jobs: [ScheduledJob]
    var id: UUID { account.id }
}

/// 大熊「取消定时」面板：点状态卡「取消定时」标签进入，可全部取消或勾选账号取消
struct DXCancelScheduleSheet: View {
    @Bindable private var store = DXStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<UUID> = []
    @State private var confirmAll = false
    @State private var confirmSelected = false

    private var scheduler: DXScheduler { DXScheduler.shared }

    private var groups: [DXJobGroup] {
        store.accounts.compactMap { acc in
            let jobs = store.jobs(for: acc.id).sorted { $0.startServerAt < $1.startServerAt }
            return jobs.isEmpty ? nil : DXJobGroup(account: acc, jobs: jobs)
        }
    }

    private var totalJobs: Int { groups.reduce(0) { $0 + $1.jobs.count } }

    private var selectedNames: String {
        groups.filter { selected.contains($0.account.id) }
            .map { store.displayName($0.account) }
            .joined(separator: "、")
    }

    var body: some View {
        NavigationStack {
            Group {
                if groups.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.largeTitle)
                            .foregroundStyle(AppTheme.textHint)
                        Text("当前没有等待中的定时任务")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.bg)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Button {
                                    confirmAll = true
                                } label: {
                                    Label("全部取消", systemImage: "xmark.circle")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(AppTheme.state("error"))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(AppTheme.state("error").opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    confirmSelected = true
                                } label: {
                                    Label("取消勾选账号（\(selected.count)）", systemImage: "checkmark.circle")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(selected.isEmpty ? AppTheme.textHint : .white)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(selected.isEmpty ? AppTheme.secondaryButtonBG : AppTheme.brand)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .disabled(selected.isEmpty)
                            }
                            ForEach(groups) { g in
                                groupCard(g)
                            }
                            Text("勾选账号后点「取消勾选账号」可取消该账号的全部定时（含关键词自动定时）；点「全部取消」清空所有账号等待中的定时。")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                        }
                        .padding()
                    }
                    .background(AppTheme.bg)
                }
            }
            .navigationTitle("取消定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("取消全部定时？", isPresented: $confirmAll) {
                Button("取消", role: .cancel) {}
                Button("全部取消", role: .destructive) {
                    scheduler.cancelAllJobs()
                    selected.removeAll()
                    dismiss()
                }
            } message: {
                Text("将取消所有账号共 \(totalJobs) 个等待中的定时任务。")
            }
            .alert("取消所选账号的定时？", isPresented: $confirmSelected) {
                Button("取消", role: .cancel) {}
                Button("取消所选", role: .destructive) {
                    scheduler.cancelJobs(accountIDs: selected)
                    selected.removeAll()
                    if groups.isEmpty { dismiss() }
                }
            } message: {
                Text("将取消以下账号的全部定时任务：\(selectedNames)")
            }
        }
    }

    private func groupCard(_ g: DXJobGroup) -> some View {
        let isSelected = selected.contains(g.account.id)
        let next = g.jobs.map { $0.targetServerAt }.min()
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if isSelected { selected.remove(g.account.id) } else { selected.insert(g.account.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? AppTheme.brand : AppTheme.textHint)
                    Text(store.displayName(g.account))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("定时 \(g.jobs.count) 个")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.state("info"))
                    if let t = next {
                        Text("· \(DXConfig.formatClock(t))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ForEach(g.jobs) { job in
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                    Text("\(job.isPriority ? "★ 关键词优先 · " : "")\(job.startServerAt > 0 ? DXConfig.formatClock(job.startServerAt) : "--:--:--") 开抢 · \(job.productTitle.isEmpty ? "商品 \(job.productID)" : job.productTitle)")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 22)
            }
        }
        .padding(10)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - 取消定时（石榴）

private struct SLWaitingGroup: Identifiable {
    let id: String
    let name: String
    let grabJobs: [SLGrabTask]
    let trialJobs: [SLTrialJob]
}

/// 石榴「取消定时」面板：0元抢购预约与试用定时一起管理，可全部取消或勾选账号取消
struct SLCancelScheduleSheet: View {
    @Bindable private var store = SLStore.shared
    @Bindable private var scheduler = SLScheduler.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var confirmAll = false
    @State private var confirmSelected = false

    private var groups: [SLWaitingGroup] {
        var out: [SLWaitingGroup] = []
        for acc in store.accounts {
            let g = store.grabTasks.filter { $0.accountIDs.contains(acc.id) }
            let t = store.trialJobs.filter { $0.accountIDs.contains(acc.id) }
            if !g.isEmpty || !t.isEmpty {
                out.append(SLWaitingGroup(id: acc.id.uuidString, name: store.displayName(acc), grabJobs: g, trialJobs: t))
            }
        }
        // 旧版未指定账号的预约（accountIDs 为空 = 全部就绪账号）
        let legacyGrab = store.grabTasks.filter { $0.accountIDs.isEmpty }
        let legacyTrial = store.trialJobs.filter { $0.accountIDs.isEmpty }
        if !legacyGrab.isEmpty || !legacyTrial.isEmpty {
            out.append(SLWaitingGroup(id: "legacy", name: "全部就绪账号（旧版预约）", grabJobs: legacyGrab, trialJobs: legacyTrial))
        }
        return out
    }

    private var totalGrab: Int { store.grabTasks.count }
    private var totalTrial: Int { store.trialJobs.count }

    private var selectedNames: String {
        groups.filter { selected.contains($0.id) }.map { $0.name }.joined(separator: "、")
    }

    var body: some View {
        NavigationStack {
            Group {
                if groups.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.largeTitle)
                            .foregroundStyle(AppTheme.textHint)
                        Text("当前没有等待中的定时任务")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.bg)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Button {
                                    confirmAll = true
                                } label: {
                                    Label("全部取消", systemImage: "xmark.circle")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(AppTheme.state("error"))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(AppTheme.state("error").opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    confirmSelected = true
                                } label: {
                                    Label("取消勾选账号（\(selected.count)）", systemImage: "checkmark.circle")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(selected.isEmpty ? AppTheme.textHint : .white)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(selected.isEmpty ? AppTheme.secondaryButtonBG : AppTheme.brand)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .disabled(selected.isEmpty)
                            }
                            ForEach(groups) { g in
                                groupCard(g)
                            }
                            Text("勾选账号后点「取消勾选账号」会把该账号从等待中的 0元抢购预约 / 试用定时中移除（某条任务没人参与时整条取消）；点「全部取消」清空所有等待中的定时。")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                        }
                        .padding()
                    }
                    .background(AppTheme.bg)
                }
            }
            .navigationTitle("取消定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("取消全部定时？", isPresented: $confirmAll) {
                Button("取消", role: .cancel) {}
                Button("全部取消", role: .destructive) {
                    scheduler.cancelAllWaiting()
                    selected.removeAll()
                    dismiss()
                }
            } message: {
                Text("将取消全部等待中的定时任务（0元抢购 \(totalGrab) 个 · 试用定时 \(totalTrial) 个）。")
            }
            .alert("取消所选账号的定时？", isPresented: $confirmSelected) {
                Button("取消", role: .cancel) {}
                Button("取消所选", role: .destructive) {
                    cancelSelected()
                    selected.removeAll()
                    if groups.isEmpty { dismiss() }
                }
            } message: {
                Text("将取消以下账号参与的等待中定时任务：\(selectedNames)")
            }
        }
    }

    private func cancelSelected() {
        if selected.contains("legacy") {
            for t in store.grabTasks where t.accountIDs.isEmpty { scheduler.cancelGrab(t.activityId) }
            for j in store.trialJobs where j.accountIDs.isEmpty { scheduler.cancelTrialJob(j.activityId) }
        }
        let ids = Set(selected.compactMap { UUID(uuidString: $0) })
        if !ids.isEmpty { scheduler.cancelWaitingAccounts(ids) }
    }

    private func groupCard(_ g: SLWaitingGroup) -> some View {
        let isSelected = selected.contains(g.id)
        let next = (g.grabJobs.map { $0.targetAt } + g.trialJobs.map { $0.targetAt }).min()
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if isSelected { selected.remove(g.id) } else { selected.insert(g.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? AppTheme.brand : AppTheme.textHint)
                    Text(g.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !g.grabJobs.isEmpty {
                        Text("0元 \(g.grabJobs.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.state("info"))
                    }
                    if !g.grabJobs.isEmpty && !g.trialJobs.isEmpty {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                    }
                    if !g.trialJobs.isEmpty {
                        Text("试用 \(g.trialJobs.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.state("warn"))
                    }
                    if let t = next {
                        Text("· \(SLConfig.clock(t))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ForEach(g.grabJobs) { job in
                taskLine(icon: "bolt.fill", color: AppTheme.state("info"),
                         text: "\(SLConfig.clock(job.targetAt)) 0元抢购 · \(job.displayTitle)")
            }
            ForEach(g.trialJobs) { job in
                taskLine(icon: "gift.fill", color: AppTheme.state("warn"),
                         text: "\(SLConfig.clock(job.targetAt)) 试用申请 · \(job.displayTitle)")
            }
        }
        .padding(10)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func taskLine(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(color)
            Text(text)
                .font(.caption2)
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 22)
    }
}

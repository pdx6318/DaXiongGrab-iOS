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

private struct LoginTarget: Identifiable {
    let id = UUID()
    let account: Account
}

struct ContentView: View {
    @Bindable private var store = DXStore.shared
    @AppStorage("dx_accounts_collapsed") private var accountsCollapsed = false
    @State private var h5Target: H5Target?
    @State private var productTarget: ProductTarget?
    @State private var loginTarget: LoginTarget?
    @State private var logExpanded = true
    @State private var showDisclaimer = false
    @State private var resultNotice: DXResultNotice?
    @State private var toastText = ""
    @State private var checkingScheduleFor: UUID?

    private var scheduler: DXScheduler { DXScheduler.shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    statusCard
                    accountsSection
                    logPanel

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
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle("大熊抢购")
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
            .sheet(item: $loginTarget) { target in
                LoginSheet(accountName: store.displayName(target.account),
                           initialPhone: target.account.phone,
                           initialPassword: target.account.password) { result in
                    applyLogin(result, to: target.account.id)
                }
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
                Alert(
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
        let running = scheduler.runningAccountIDs.count
        let waiting = scheduler.waitingAccountIDs.count
        let next = store.jobs.map { $0.targetServerAt }.min()
        let title: String = {
            if running > 0 && waiting > 0 { return "抢购中 \(running) 个 · 定时等待 \(waiting) 个" }
            if running > 0 { return "抢购任务进行中（\(running) 个账号）" }
            if waiting > 0 { return "定时等待中（\(waiting) 个任务）" }
            return "空闲中"
        }()
        let subtitle: String = {
            if let next = next, next > store.nowServerMs {
                return "下一次启动：\(DXConfig.formatClock(next)) · 还有 \(DXConfig.countdown(next - store.nowServerMs))"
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
        let now = store.nowServerMs
        var scheduled = 0
        for acc in store.accounts {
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
        return (scheduled, max(0, store.accounts.count - scheduled), next)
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
                            Text("已登录 \(store.accounts.count)")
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
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                Button("+ 添加账号") {
                    store.addAccount()
                    store.log("账号", "已添加账号")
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
                            onLogin: { loginTarget = LoginTarget(account: account) },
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
                    .onChange(of: store.logs.count) { _, _ in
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

    private func applyLogin(_ result: LoginResultData, to accountID: UUID) {
        guard var account = store.account(accountID) else { return }
        account.session = result.session
        if !result.userJson.isEmpty { account.userJson = result.userJson }
        if !result.phone.isEmpty { account.phone = result.phone }
        if !result.password.isEmpty { account.password = result.password }
        store.updateAccount(account)
        let name = store.displayName(account)
        store.log(name, "登录成功，已获取 Cookie，正在识别用户名…")
        Task {
            let display = await DXAPI.fetchDisplayName(result.session)
            if !display.isEmpty, var a = store.account(accountID) {
                a.name = display
                store.updateAccount(a)
            }
        }
    }
}

/// 底部标签：抢购（大熊模块） + 石榴抢购（独立模块） + 设置（关键词提醒 / PushPlus，两模块共用）
struct RootTabView: View {
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            ContentView()
                .tabItem { Label("大熊抢购", systemImage: "flame.fill") }
                .tag(0)
            SLHomeView()
                .tabItem { Label("石榴抢购", systemImage: "bag.fill") }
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
    }
}

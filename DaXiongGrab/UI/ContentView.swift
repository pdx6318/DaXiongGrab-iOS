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

    static func == (lhs: ProductTarget, rhs: ProductTarget) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct LoginTarget: Identifiable {
    let id = UUID()
    let account: Account
}

struct ContentView: View {
    @Bindable private var store = DXStore.shared
    @State private var h5Target: H5Target?
    @State private var productTarget: ProductTarget?
    @State private var loginTarget: LoginTarget?
    @State private var logExpanded = true
    @State private var showDisclaimer = false
    @State private var resultNotice: DXResultNotice?

    private var scheduler: DXScheduler { DXScheduler.shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header

                    statusCard

                    toolbar

                    if store.accounts.isEmpty {
                        Text("暂无账号，点击下方「添加账号」创建")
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
                                    if !scheduler.scheduleSelected(accountID: account.id) {
                                        productTarget = ProductTarget(accountID: account.id)
                                    }
                                },
                                onOpenProducts: { productTarget = ProductTarget(accountID: account.id) },
                                onOpenH5: { kind in h5Target = H5Target(account: account, kind: kind) },
                                onDelete: { store.deleteAccount(account.id) }
                            )
                        }
                    }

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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("0元购预告 ›") { productTarget = ProductTarget(accountID: nil) }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.brand)
                        .buttonStyle(.plain)
                }
            }
            .navigationDestination(item: $h5Target) { target in
                H5CenterView(account: target.account, kind: target.kind)
            }
            .navigationDestination(item: $productTarget) { target in
                ProductListView(targetAccountID: target.accountID, onScheduled: {})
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
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("抢")
                .font(.title.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(AppTheme.brand)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text("大熊抢购")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(AppTheme.textPrimary)
                Text("多账号 · 独立商品 · 独立定时")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
            Spacer()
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
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(running > 0 ? AppTheme.state("running") : (waiting > 0 ? AppTheme.state("info") : AppTheme.state("idle")))
                    .frame(width: 9, height: 9)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            Divider()
            Toggle(isOn: Binding(
                get: { store.keepAliveEnabled },
                set: { scheduler.setKeepAliveEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("后台定时保活（静音音频）")
                        .font(.subheadline.weight(.medium))
                    Text("仅定时任务 / 抢购进行中启用，锁屏也能准点开抢；自签名安装适用")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
            }
            .tint(AppTheme.brand)
        }
        .dxCard()
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button("+ 添加账号") {
                store.addAccount()
                store.log("系统", "已添加账号")
            }
            .buttonStyle(DXPrimaryButton())
            Button("0元购预告 ›") { productTarget = ProductTarget(accountID: nil) }
                .buttonStyle(DXOutlineButton())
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

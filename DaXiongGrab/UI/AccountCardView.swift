import SwiftUI

enum H5Kind: String {
    case mine
    case task

    var title: String { self == .mine ? "我的" : "任务中心" }
    var url: String { self == .mine ? DXConfig.h5MineURL : DXConfig.h5TaskURL }
}

struct AccountCardView: View {
    let account: Account
    let displayName: String
    var onLogin: () -> Void
    var onRun: () -> Void
    var onStop: () -> Void
    var onSchedule: () -> Void
    var onOpenProducts: () -> Void
    var onOpenH5: (H5Kind) -> Void
    var onDelete: () -> Void

    @Bindable private var store = DXStore.shared
    @State private var collapsed: Bool
    @State private var cookieExpanded = false
    @State private var showDeleteConfirm = false

    init(account: Account,
         displayName: String,
         onLogin: @escaping () -> Void,
         onRun: @escaping () -> Void,
         onStop: @escaping () -> Void,
         onSchedule: @escaping () -> Void,
         onOpenProducts: @escaping () -> Void,
         onOpenH5: @escaping (H5Kind) -> Void,
         onDelete: @escaping () -> Void) {
        self.account = account
        self.displayName = displayName
        self.onLogin = onLogin
        self.onRun = onRun
        self.onStop = onStop
        self.onSchedule = onSchedule
        self.onOpenProducts = onOpenProducts
        self.onOpenH5 = onOpenH5
        self.onDelete = onDelete
        _collapsed = State(initialValue: UserDefaults.standard.bool(forKey: "dx_collapsed_\(account.id.uuidString)"))
    }

    private var scheduler: DXScheduler { DXScheduler.shared }
    private var isActive: Bool {
        accountsActive || account.state == .scheduled || account.state == .waiting
    }
    private var accountsActive: Bool {
        scheduler.runningAccountIDs.contains(account.id) || scheduler.waitingAccountIDs.contains(account.id)
    }
    private var effectiveState: AccountState {
        if account.state == .idle,
           let job = store.job(for: account.id), job.targetServerAt > store.nowServerMs {
            return .scheduled
        }
        return account.state
    }
    private var targetAt: Int64 {
        store.job(for: account.id)?.targetServerAt ?? account.targetServerAt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if !collapsed {
                contentRows
            }
        }
        .dxCard()
        .confirmationDialog("删除该账号？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) { onDelete() }
            Button("取消", role: .cancel) {}
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { toggleCollapsed() }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(AppTheme.state(effectiveState.colorName))
                        .frame(width: 8, height: 8)
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    Text(effectiveState.text + (effectiveState == .scheduled || effectiveState == .waiting
                                                ? " \(DXConfig.formatClock(targetAt))" : ""))
                        .font(.caption2)
                        .foregroundStyle(AppTheme.state(effectiveState.colorName))
                        .lineLimit(1)
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 2)
            Button("我的 ›") { onOpenH5(.mine) }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.brand)
                .buttonStyle(.plain)
            Button("任务 ›") { onOpenH5(.task) }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.brand)
                .buttonStyle(.plain)
            Button {
                showDeleteConfirm = true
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("商品ID", text: $store[accountID: account.id, field: \.productId])
                    .keyboardType(.numberPad)
                    .textFieldStyle(.plain)
                    .dxInput(monospaced: true)
                    .frame(width: 118)
                    .disabled(isActive)
                Button("登录") { onLogin() }
                    .buttonStyle(DXOutlineButton())
                    .disabled(isActive)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button {
                        withAnimation { cookieExpanded.toggle() }
                    } label: {
                        Text(cookieExpanded ? "Cookie ▴" : "Cookie ▾")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    if !account.hasSession {
                        Text("未登录")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.state("warn"))
                    } else {
                        Text("已登录")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.state("success"))
                    }
                }
                if cookieExpanded {
                    TextField("PHPSESSID（登录后自动填入）", text: $store[accountID: account.id, field: \.session])
                        .textFieldStyle(.plain)
                        .dxInput()
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .disabled(isActive)
                    Text("Cookie 仅保存在本机；登录成功后自动显示用户名，无需手动填写")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
            }

            if effectiveState == .scheduled || effectiveState == .waiting {
                let left = targetAt - store.nowServerMs
                Text(left > 0 ? "还有 \(DXConfig.countdown(left)) · \(account.displayProduct)" : "即将开始…")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("info"))
            } else if isActive {
                Text("执行中…")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            } else if !account.productTitle.isEmpty {
                Text("已选：\(account.productTitle)")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
            } else {
                Button("点此从 0元购 商品列表选商品定时") { onOpenProducts() }
                    .font(.caption)
                    .foregroundStyle(AppTheme.brand)
                    .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                if isActive {
                    Button("停止") { onStop() }
                        .buttonStyle(DXSecondaryButton())
                        .frame(maxWidth: .infinity)
                } else {
                    Button("运行") { onRun() }
                        .buttonStyle(DXPrimaryButton())
                        .frame(maxWidth: .infinity)
                }

                Button(accountsActive ? "定时运行中..." : "定时运行") {
                    if accountsActive { onStop() } else { onSchedule() }
                }
                .buttonStyle(DXOutlineButton())
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "dx_collapsed_\(account.id.uuidString)")
    }
}

struct DXPrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .frame(height: 36)
            .padding(.horizontal, 12)
            .background(configuration.isPressed ? AppTheme.brandDark : AppTheme.brand)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct DXSecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AppTheme.textSecondary)
            .frame(height: 36)
            .padding(.horizontal, 12)
            .background(AppTheme.secondaryButtonBG)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct DXOutlineButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.medium))
            .foregroundStyle(AppTheme.brand)
            .frame(height: 36)
            .padding(.horizontal, 12)
            .background(configuration.isPressed ? AppTheme.brandSoft : AppTheme.card)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(AppTheme.brand, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

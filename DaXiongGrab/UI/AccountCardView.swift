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
    var onEdit: () -> Void
    var onRun: () -> Void
    var onStop: () -> Void
    var onSchedule: () -> Void
    var onOpenProducts: () -> Void
    var onOpenH5: (H5Kind) -> Void
    var onDelete: () -> Void

    @Bindable private var store = DXStore.shared
    @State private var collapsed: Bool
    @State private var showDeleteConfirm = false

    init(account: Account,
         displayName: String,
         onEdit: @escaping () -> Void,
         onRun: @escaping () -> Void,
         onStop: @escaping () -> Void,
         onSchedule: @escaping () -> Void,
         onOpenProducts: @escaping () -> Void,
         onOpenH5: @escaping (H5Kind) -> Void,
         onDelete: @escaping () -> Void) {
        self.account = account
        self.displayName = displayName
        self.onEdit = onEdit
        self.onRun = onRun
        self.onStop = onStop
        self.onSchedule = onSchedule
        self.onOpenProducts = onOpenProducts
        self.onOpenH5 = onOpenH5
        self.onDelete = onDelete
        _collapsed = State(initialValue: UserDefaults.standard.bool(forKey: "dx_collapsed_\(account.id.uuidString)"))
    }

    private var scheduler: DXScheduler { DXScheduler.shared }
    private var pendingJobs: [ScheduledJob] { store.jobs(for: account.id) }
    private var isRunning: Bool {
        scheduler.runningAccountIDs.contains(account.id) || account.state == .running
    }
    private var isActive: Bool {
        isRunning || !pendingJobs.isEmpty || account.state == .scheduled || account.state == .waiting
    }
    private var activeLimit: DXGrabLimit? {
        store.grabLimit(accountID: account.id)
    }
    /// 近30天抢购上限拦截中：到期前不参与任何抢购活动
    private var isLimited: Bool { activeLimit != nil }
    private var effectiveState: AccountState {
        if activeLimit != nil { return .limited }
        if isRunning { return .running }
        if !pendingJobs.isEmpty { return .scheduled }
        if account.state == .limited { return .idle }
        if account.state == .scheduled || account.state == .waiting { return .scheduled }
        return account.state
    }
    private var targetAt: Int64 {
        pendingJobs.first?.targetServerAt ?? account.targetServerAt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if let limit = activeLimit {
                limitNotice(limit)
            }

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
                    Text(account.hasSession ? "已登录" : "未登录")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(account.hasSession ? AppTheme.state("success") : AppTheme.state("warn"))
                    Text(effectiveState == .scheduled && pendingJobs.count > 1
                         ? "定时中 ×\(pendingJobs.count)"
                         : effectiveState.text + (effectiveState == .scheduled || effectiveState == .waiting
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

    /// 近30天抢购上限提示：折叠状态也展示，避免误点运行/定时
    private func limitNotice(_ limit: DXGrabLimit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
                Text(limit.message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.state("error"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("截止 \(limit.untilDateText) 前该账号不参与抢购 / 定时 / 自动定时（还有 \(limit.remainingText(now: DXClock.nowServerMs()))），到期自动恢复。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.state("error").opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(AppTheme.state("error").opacity(0.35), lineWidth: 1)
        }
    }

    private var contentRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 商品ID、登陆、运行/停止、定时运行 全部排在同一行，减少卡片高度
            HStack(spacing: 6) {
                TextField("商品ID", text: $store[accountID: account.id, field: \.productId])
                    .keyboardType(.numberPad)
                    .textFieldStyle(.plain)
                    .dxInput(monospaced: true)
                    .frame(width: 112)
                    .disabled(isRunning || isLimited)
                Button("编辑") { onEdit() }
                    .buttonStyle(DXOutlineButton(compact: true))
                    .disabled(isRunning)
                if isRunning {
                    Button("停止") { onStop() }
                        .buttonStyle(DXSecondaryButton(compact: true))
                } else {
                    Button("运行") { onRun() }
                        .buttonStyle(DXPrimaryButton(compact: true))
                        .disabled(isLimited)
                        .opacity(isLimited ? 0.42 : 1)
                }
                let full = pendingJobs.filter { !$0.isPriority }.count >= 2
                Button("定时运行") { onSchedule() }
                    .buttonStyle(DXOutlineButton(compact: true))
                    .disabled(isLimited || isRunning || full)
                    .opacity((isLimited || isRunning || full) ? 0.42 : 1)
                Spacer(minLength: 0)
            }

            if !pendingJobs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(pendingJobs) { job in
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let left = job.targetServerAt - DXClock.nowServerMs()
                        HStack(alignment: .center, spacing: 6) {
                            Image(systemName: "clock")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.state("info"))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(job.isPriority ? "★ 关键词优先 · " : "")\(DXConfig.formatClock(job.startServerAt)) 开抢 · \(job.productTitle.isEmpty ? "商品 \(job.productID)" : job.productTitle)")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textPrimary)
                                    .lineLimit(1)
                                Text(left > 0
                                     ? "还有 \(DXConfig.countdown(left)) · \(DXConfig.formatClock(job.targetServerAt)) 启动"
                                     : "即将开始…")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.state("info"))
                            }
                            Spacer(minLength: 2)
                            Button("取消") {
                                scheduler.cancelJob(job)
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AppTheme.textHint)
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(AppTheme.logBG)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    }
                    if pendingJobs.filter({ !$0.isPriority }).count >= 2 {
                        Text("该账号手动定时已满 2 个（关键词优先定时不计入），需先取消一个才能再加")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.textHint)
                    }
                }
            } else if isRunning {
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
        }
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "dx_collapsed_\(account.id.uuidString)")
    }
}

struct DXPrimaryButton: ButtonStyle {
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(height: compact ? 34 : 36)
            .padding(.horizontal, compact ? 10 : 12)
            .background(configuration.isPressed ? AppTheme.brandDark : AppTheme.brand)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct DXSecondaryButton: ButtonStyle {
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AppTheme.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(height: compact ? 34 : 36)
            .padding(.horizontal, compact ? 10 : 12)
            .background(AppTheme.secondaryButtonBG)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct DXOutlineButton: ButtonStyle {
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.medium))
            .foregroundStyle(AppTheme.brand)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(height: compact ? 34 : 36)
            .padding(.horizontal, compact ? 10 : 12)
            .background(configuration.isPressed ? AppTheme.brandSoft : AppTheme.card)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(AppTheme.brand, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

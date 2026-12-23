import SwiftUI

/// 根视图：未激活 / 已到期 / 已停用时显示强制激活页，激活后进入主界面；
/// 授权失效瞬间自动停止所有定时与抢购任务，回到激活页。
struct LicenseRootView: View {
    @State private var manager = LicenseManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if manager.status.isActive {
                RootTabView()
            } else {
                LicenseGateView(renewMode: false)
            }
        }
        .task { await manager.startAsync() }
        .onAppear {
            if manager.status.isActive { onLicenseActive() }
        }
        .onChange(of: manager.status.isActive) { _, active in
            if active {
                onLicenseActive()
            } else {
                DXScheduler.shared.cancelAllForLicenseLock()
                SLScheduler.shared.cancelAllForLicenseLock()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                manager.onForeground()
                if manager.status.isActive { onLicenseActive() }
            case .background:
                DXStore.shared.save()
                SLStore.shared.save()
            default:
                break
            }
        }
    }

    private func onLicenseActive() {
        DXScheduler.shared.bootstrap()
        DXStore.shared.pruneExpiredGrabLimits()
        Task { @MainActor in
            await DXKeywordAlerts.shared.checkIfDue()
            await SLScheduler.shared.checkIfDue()
            DXStore.shared.save()
            SLStore.shared.save()
        }
    }
}

/// 强制激活 / 续期页（对应安卓 AuthActivity）
struct LicenseGateView: View {
    /// true：从设置页「输入卡密 / 续期」进入的续期模式（即使当前授权有效也停留在本页输入卡密）
    let renewMode: Bool
    var onDone: (() -> Void)? = nil

    @State private var manager = LicenseManager.shared
    @State private var cardText = ""
    @State private var busy = false
    @State private var feedback = ""
    @State private var feedbackIsError = false
    @State private var serverInput = ""
    @State private var serverAlert = false
    @FocusState private var cardFocused: Bool

    var body: some View {
        let st = manager.status
        ScrollView {
            VStack(spacing: 14) {
                header
                stateCard(st)
                deviceCard(st)
                inputCard(st)
                notesCard
            }
            .padding(16)
            .padding(.bottom, 12)
        }
        .background(AppTheme.bg.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .task { await manager.sync(force: false) }
        .alert("备用授权服务器地址", isPresented: $serverAlert) {
            TextField("https://你的域名/auth.json", text: $serverInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("保存") {
                LicenseConfig.customURL = serverInput
                let saved = LicenseConfig.customURL
                setFeedback(saved.isEmpty ? "已恢复默认授权服务器" : "已保存：\(saved)", error: false)
            }
            Button("恢复默认") {
                LicenseConfig.customURL = ""
                setFeedback("已恢复默认授权服务器", error: false)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("默认会自动尝试多个国内可访问的镜像。若全部连接失败，可填写自己的 auth.json 地址（自建空间 / 对象存储等，以 http(s):// 开头；也支持只填目录）。")
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .fill(LinearGradient(colors: [AppTheme.brand, AppTheme.brandDark],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 76, height: 76)
                    .shadow(color: AppTheme.brand.opacity(0.35), radius: 12, y: 6)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text("抢购助手")
                .font(.title2.weight(.bold))
                .foregroundStyle(AppTheme.textPrimary)
            Text("授权激活 · 激活后使用")
                .font(.footnote)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // MARK: - 状态卡片

    private func stateTitle(_ st: LicenseStatus) -> String {
        switch st.state {
        case .active: return st.freeAccess ? "限时免费" : "已激活"
        case .expired: return "授权已到期"
        case .revoked: return "授权已停用"
        case .unactivated: return "未激活"
        }
    }

    private func stateColor(_ st: LicenseStatus) -> Color {
        switch st.state {
        case .active: return AppTheme.state("success")
        case .expired: return AppTheme.state("warn")
        case .revoked: return AppTheme.state("error")
        case .unactivated: return AppTheme.textPrimary
        }
    }

    private func stateIcon(_ st: LicenseStatus) -> String {
        switch st.state {
        case .active: return st.freeAccess ? "gift.fill" : "checkmark.seal.fill"
        case .expired: return "clock.badge.exclamationmark.fill"
        case .revoked: return "xmark.octagon.fill"
        case .unactivated: return "key.horizontal.fill"
        }
    }

    private func stateMessage(_ st: LicenseStatus) -> String {
        switch st.state {
        case .active:
            return st.freeAccess ? "当前为免费使用期，无需卡密即可使用；免费结束后请购买卡密激活。" : "授权使用中"
        case .expired:
            return "到期时间：\(LicenseManager.formatExpire(st.expireAt))\n输入新卡密即可继续使用"
        case .revoked:
            return st.message.isEmpty ? "授权已失效，请重新激活" : st.message
        case .unactivated:
            return "请输入卡密激活；从激活成功那一刻开始计时"
        }
    }

    private func detailLine(_ st: LicenseStatus) -> String {
        let base = "到期 \(LicenseManager.formatExpire(st.expireAt)) · \(LicenseManager.cardTypeName(st.minutes))"
        return st.cardId.isEmpty ? base : base + " · 卡密 \(st.cardId)"
    }

    private func stateCard(_ st: LicenseStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: stateIcon(st))
                    .font(.title3)
                    .foregroundStyle(stateColor(st))
                Text(stateTitle(st))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(stateColor(st))
                Spacer()
            }
            Text(stateMessage(st))
                .font(.subheadline)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if st.isActive && !st.freeAccess {
                Text("剩余 \(LicenseManager.formatRemain(st.remainMs))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.state("success"))
                Text(detailLine(st))
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            } else if st.isActive && st.freeAccess {
                Text("免费使用中（不限时长）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.state("success"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
    }

    // MARK: - 设备码

    private func deviceCard(_ st: LicenseStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本机设备码")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.textSecondary)
            Text(st.deviceCode)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .foregroundStyle(AppTheme.textPrimary)
                .kerning(3)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.6) {
                    serverInput = LicenseConfig.customURL
                    serverAlert = true
                }
            Button {
                UIPasteboard.general.string = st.deviceCode
                setFeedback("已复制：\(st.deviceCode)", error: false)
            } label: {
                Label("复制设备码", systemImage: "doc.on.doc")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(AppTheme.secondaryButtonBG)
                    .foregroundStyle(AppTheme.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            Text("把设备码发给卖家可直接开通试用 / 续期（无需卡密）；换机后设备码会变化。\n长按设备码可设置备用授权服务器地址（高级）。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
    }

    // MARK: - 输入卡密

    private func inputCard(_ st: LicenseStatus) -> some View {
        let activePaid = st.isActive && !st.freeAccess
        return VStack(alignment: .leading, spacing: 10) {
            Text("输入卡密")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.textSecondary)
            HStack(spacing: 8) {
                TextField(activePaid ? "粘贴新卡密可续期（剩余时长顺延）" : "粘贴卡密（\(LicenseConfig.cardPrefix). 开头）", text: $cardText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .focused($cardFocused)
                    .dxInput(height: 40, monospaced: true)
                    .disabled(busy)
                Button("粘贴") { pasteCard() }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(AppTheme.brandSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .buttonStyle(.plain)
                    .disabled(busy)
            }
            Button {
                submit()
            } label: {
                HStack(spacing: 6) {
                    if busy {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.85)
                    }
                    Text(busy ? "正在验证卡密并连接授权服务器…" : (activePaid ? "激活 / 续期" : "立即激活"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(AppTheme.brand.opacity(busy ? 0.6 : 1))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(busy)
            if !feedback.isEmpty {
                Text(feedback)
                    .font(.footnote)
                    .foregroundStyle(feedbackIsError ? AppTheme.state("error") : AppTheme.state("success"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
    }

    // MARK: - 说明

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            noteRow("卡密从激活成功那一刻开始计时，到期自动锁定")
            noteRow("一张卡密仅限一台设备使用，换机请联系卖家解绑")
            noteRow("内置多个免代理镜像；全部连不上时会自动离线激活，联网后继续同步授权状态")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
    }

    private func noteRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("·")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
            Text(text)
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 交互

    private func setFeedback(_ text: String, error: Bool) {
        feedback = text
        feedbackIsError = error
    }

    private func pasteCard() {
        guard let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            setFeedback("请先复制卡密（剪贴板为空）", error: true)
            return
        }
        cardText = s
        setFeedback("", error: false)
    }

    private func submit() {
        guard !busy else { return }
        if cardText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setFeedback("请先粘贴或输入卡密", error: true)
            cardFocused = true
            return
        }
        busy = true
        setFeedback("", error: false)
        let raw = cardText
        Task { @MainActor in
            do {
                let st = try await manager.activate(rawCard: raw)
                busy = false
                if st.freeAccess {
                    setFeedback("当前限时免费中，无需卡密", error: false)
                } else {
                    let remain = LicenseManager.formatRemain(st.remainMs)
                    setFeedback(st.offline
                                ? "离线激活成功，剩余 \(remain)（联网后自动校验）"
                                : "激活成功，剩余 \(remain)", error: false)
                }
                cardText = ""
                cardFocused = false
                if renewMode { onDone?() }
            } catch let e as LicenseError {
                busy = false
                setFeedback(e.message, error: true)
            } catch {
                busy = false
                setFeedback("激活失败，请稍后重试", error: true)
            }
        }
    }
}

/// 续期弹层（设置页「输入卡密 / 续期」）
struct LicenseRenewSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LicenseGateView(renewMode: true, onDone: { dismiss() })
                .navigationTitle("卡密续期")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
    }
}

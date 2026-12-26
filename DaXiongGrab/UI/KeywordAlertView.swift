import SwiftUI
import NetworkExtension
import UIKit

/// 「设置」标签页：关键词提醒（多关键词 + 每半小时检测 + 本地通知 + PushPlus 推送）
struct KeywordAlertView: View {
    @Bindable private var store = DXStore.shared
    @Bindable private var alerts = DXKeywordAlerts.shared
    @Bindable private var slStore = SLStore.shared
    @State private var newKeyword = ""
    @State private var testing = false
    @State private var pushMessage = ""
    @State private var pushplusExpanded = false
    @State private var editingToken = false
    @State private var systemLogExpanded = true
    @State private var introExpanded = true
    @State private var autoExpanded = false
    @State private var keywordsExpanded = true
    @State private var keepAliveExpanded = true
    @State private var license = LicenseManager.shared
    @State private var showRenewSheet = false
    @State private var statusExpanded = true
    @State private var licenseExpanded = false
    @State private var orderCheckExpanded = true
    @State private var orderChecking = false
    @State private var vpnDisabledAlert = false
    @State private var highlightKeepAlive = false
    @Bindable private var deepLink = DXDeepLinkRouter.shared

    private static let sectionIDs = [
        "intro", "keywords", "auto", "status", "keepAlive",
        "pushplus", "orderCheck", "license", "systemLog"
    ]

    private var keywords: [String] { store.alertSettings.cleanedKeywords }
    private var token: String { store.alertSettings.pushplusToken }
    private var enabled: Bool { store.alertSettings.enabled }

    private var enabledBinding: Binding<Bool> {
        Binding(get: { store.alertSettings.enabled },
                set: { value in
                    var s = store.alertSettings
                    s.enabled = value
                    store.alertSettings = s
                    store.save()
                    alerts.restart()
                    DXScheduler.shared.syncKeepAlive()
                    store.logSystem("提醒", value ? "已开启关键词提醒（检测时段 \(store.alertSettings.timeRangeText)，\(store.alertSettings.intervalText)检测一次）" : "已关闭关键词提醒")
                    if value { Task { await alerts.checkIfDue() } }
                })
    }

    private var tokenBinding: Binding<String> {
        Binding(get: { store.alertSettings.pushplusToken },
                set: { value in
                    var s = store.alertSettings
                    s.pushplusToken = value
                    store.alertSettings = s
                    store.save()
                })
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        DXReorderableStack(
                            page: "settings",
                            allIDs: Self.sectionIDs,
                            available: enabled ? Self.sectionIDs : ["intro", "keepAlive", "orderCheck", "license", "systemLog"]
                        ) { key in
                            settingsSection(key)
                        }
                        HStack(spacing: 6) {
                            Text("抢购助手 \(DXAppInfo.text)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(AppTheme.textHint)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 2)
                    }
                    .padding()
                }
                .background(AppTheme.bg)
                .onAppear {
                    focusKeepAliveDeepLink(proxy: proxy)
                }
                .onChange(of: deepLink.keepAliveToken) { _, _ in
                    focusKeepAliveDeepLink(proxy: proxy)
                }
            }
            .navigationTitle("关键词提醒 · 推送设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if alerts.nextCheckAt == 0 && alerts.isEnabledAndReady {
                    alerts.restart()
                }
                Task { await DXVPNTunnelManager.shared.syncFromPreferences() }
            }

            .onReceive(NotificationCenter.default.publisher(for: DXVPNTunnelManager.vpnDisabledAlertNotification)) { _ in
                vpnDisabledAlert = true
            }
            .alert("VPN 通道已关闭", isPresented: $vpnDisabledAlert) {
                Button("知道了") {}
            } message: {
                Text("后台定时任务已停止。请重新开启 VPN 通道，或切换为音频 / 定位保活，避免错过开抢。")
            }
        }
    }

    /// 从「VPN 通道已关闭」通知进入：展开、高亮并等待设置页真正显示后再滚动到「后台保活（三选一）」开关，
    /// 同时自动重新开启 VPN 通道定时任务（开关状态跟随实际运行状态）
    @MainActor
    private func focusKeepAliveDeepLink(proxy: ScrollViewProxy) {
        guard deepLink.takeKeepAliveFocus() else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            keepAliveExpanded = true
            highlightKeepAlive = true
        }
        Task { @MainActor in
            await DXVPNTunnelManager.shared.reenableFromNotification()
        }
        Task { @MainActor in
            // 等待根标签页切换到「设置」并完成展开布局后再定位，随后再补一次滚动确保停在开关处
            try? await Task.sleep(nanoseconds: 350_000_000)
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo("keepAlive", anchor: .top)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo("keepAlive", anchor: .top)
            }
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            withAnimation { highlightKeepAlive = false }
        }
    }

    @ViewBuilder
    private func settingsSection(_ key: String) -> some View {
        switch key {
        case "intro": introCard
        case "keywords": keywordsCard
        case "auto": autoScheduleCard
        case "status": statusCard
        case "keepAlive": keepAliveCard
        case "pushplus": pushplusCard
        case "orderCheck": orderCheckCard
        case "license": licenseCard
        case "systemLog": systemLogCard
        default: EmptyView()
        }
    }

    // MARK: - 授权信息

    private func licenseBadge(_ st: LicenseStatus) -> String {
        if st.isActive { return st.freeAccess ? "限时免费" : "已激活" }
        switch st.state {
        case .expired: return "已到期"
        case .revoked: return "已停用"
        default: return "未激活"
        }
    }

    private func licenseBadgeColor(_ st: LicenseStatus) -> Color {
        if st.isActive { return AppTheme.state("success") }
        switch st.state {
        case .expired: return AppTheme.state("warn")
        case .revoked: return AppTheme.state("error")
        default: return AppTheme.textSecondary
        }
    }

    private var licenseCard: some View {
        let st = license.status
        let paidActive = st.isActive && !st.freeAccess
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { licenseExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(AppTheme.brand)
                    Text("授权信息")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Text(licenseBadge(st))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(licenseBadgeColor(st))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(licenseBadgeColor(st).opacity(0.12))
                        .clipShape(Capsule())
                    Image(systemName: licenseExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)
            if licenseExpanded {
                Text(license.summaryLine)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if paidActive {
                    Text("类型：\(LicenseManager.cardTypeName(st.minutes))\(st.cardId.isEmpty ? "" : " · 卡密 \(st.cardId)")")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                    if st.offline {
                        Text("当前为离线激活，联网后会自动同步校验。")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "iphone")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textHint)
                    Text("设备码 \(st.deviceCode)")
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Button("复制") {
                        UIPasteboard.general.string = st.deviceCode
                        store.logSystem("授权", "已复制设备码：\(st.deviceCode)")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                }
                Button {
                    showRenewSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "ticket.fill")
                        Text(paidActive ? "输入卡密 / 续期" : "输入卡密激活")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(AppTheme.brand)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
        .sheet(isPresented: $showRenewSheet) {
            LicenseRenewSheet()
        }
    }

    // MARK: - 说明与开关

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { introExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bell.badge.fill")
                            .foregroundStyle(AppTheme.brand)
                        Text("关键词提醒")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(enabled ? "已开启" : "已关闭")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(enabled ? AppTheme.state("success") : AppTheme.textHint)
                        Image(systemName: introExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.textHint)
                    }
                    .contentShape(Rectangle())
                    .dxSortableHeader()
                }
                .buttonStyle(.plain)
                Toggle("", isOn: enabledBinding)
                    .labelsHidden()
                    .tint(AppTheme.brand)
                    .scaleEffect(0.8)
                    .frame(width: 40)
                    .accessibilityLabel("开启关键词提醒")
            }
            if !introExpanded {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { introExpanded = true }
                } label: {
                    Text("展开查看说明")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
                .buttonStyle(.plain)
            }
            if introExpanded {
                Text("开启后在检测时段内按间隔扫描大熊「即将开始」与石榴即将开抢 / 有库存商品，标题含任一关键词即本机通知（填了 PushPlus 同步推送微信）；开启「命中后自动定时抢购」还会自动创建定时。关闭后相关栏目隐藏。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("后台保活：锁屏 / 切后台时由保活通道维持运行；上划彻底关闭 App 后会被系统终止，靠开抢前提醒点击补抢。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)

                if enabled {
                    Divider()
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                        Text("检测时段")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer(minLength: 4)
                        DatePicker("", selection: startTimeBinding, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .environment(\.timeZone, DXConfig.beijingZone)
                        Text("至")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                        DatePicker("", selection: endTimeBinding, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .environment(\.timeZone, DXConfig.beijingZone)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "timer")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textHint)
                        Text("检测间隔")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer(minLength: 4)
                        Stepper(value: intervalBinding, in: 1...720) {
                            Text(store.alertSettings.intervalText)
                                .font(.footnote.weight(.medium).monospacedDigit())
                                .foregroundStyle(AppTheme.textPrimary)
                        }
                        .fixedSize()
                    }
                    Text("默认 06:00–23:00、每 30 分钟检测一次；开始与结束时间相同表示全天，结束早于开始表示跨午夜。时段外不自动检测，「立即检测」不受限制。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("总开关已关闭，关键词、自动定时、检测状态与 PushPlus 栏目已隐藏；后台保活仍可单独设置。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .dxCard()
    }

    // MARK: - 检测时段 / 间隔设置

    private func applyAlertConfig(_ body: (inout DXAlertSettings) -> Void) {
        var s = store.alertSettings
        body(&s)
        store.alertSettings = s
        store.save()
        alerts.restart()
    }

    private var intervalBinding: Binding<Int> {
        Binding(get: { store.alertSettings.clampedIntervalMin },
                set: { v in applyAlertConfig { $0.checkIntervalMin = max(1, min(720, v)) } })
    }

    private func timeBinding(_ kp: WritableKeyPath<DXAlertSettings, Int>) -> Binding<Date> {
        Binding(get: {
            let mins = store.alertSettings[keyPath: kp]
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = DXConfig.beijingZone
            var comps = cal.dateComponents([.year, .month, .day], from: Date())
            comps.hour = max(0, min(23, mins / 60))
            comps.minute = max(0, min(59, mins % 60))
            comps.second = 0
            return cal.date(from: comps) ?? Date()
        }, set: { date in
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = DXConfig.beijingZone
            let comps = cal.dateComponents([.hour, .minute], from: date)
            let m = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            applyAlertConfig { $0[keyPath: kp] = max(0, min(1439, m)) }
        })
    }

    private var startTimeBinding: Binding<Date> { timeBinding(\.activeStartMinute) }
    private var endTimeBinding: Binding<Date> { timeBinding(\.activeEndMinute) }

    // MARK: - 关键词

    private var keywordsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { keywordsExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("关键词（可设置多个）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Text("\(keywords.count) 个")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                    Image(systemName: keywordsExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)
            if keywordsExpanded {
                if keywords.isEmpty {
                    Text("还没有关键词。添加后，标题包含任意一个关键词的商品都会提醒。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textHint)
                } else {
                    // 紧凑流式排布：按内容宽度自然换行，避免网格造成的松垮零乱
                    FlowLayout(spacing: 8, lineSpacing: 8) {
                        ForEach(keywords, id: \.self) { kw in
                            HStack(spacing: 4) {
                                Text(kw)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(AppTheme.brand)
                                    .lineLimit(1)
                                Button {
                                    removeKeyword(kw)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.textHint)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(AppTheme.brandSoft)
                            .clipShape(Capsule())
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("输入关键词，如：抽纸", text: $newKeyword)
                        .textFieldStyle(.plain)
                        .dxInput()
                        .submitLabel(.done)
                        .autocorrectionDisabled(true)
                        .onSubmit { addKeyword() }
                    Button("添加") { addKeyword() }
                        .buttonStyle(DXPrimaryButton(compact: true))
                }
                Text("可用逗号一次添加多个；标题包含任一词即命中（不区分大小写）。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            }
        }
        .dxCard()
    }

    // MARK: - 命中后自动定时抢购

    private var autoScheduleEnabledBinding: Binding<Bool> {
        Binding(get: { store.alertSettings.autoScheduleEnabled },
                set: { value in
                    var s = store.alertSettings
                    s.autoScheduleEnabled = value
                    if value { s.autoHandledIds = [] }
                    store.alertSettings = s
                    store.save()
                    store.logSystem("提醒", value ? "已开启命中关键词自动定时抢购" : "已关闭命中关键词自动定时抢购")
                    DXScheduler.shared.syncKeepAlive()
                    if value && store.alertSettings.enabled && !keywords.isEmpty {
                        Task { await alerts.performCheck(manual: false) }
                    }
                })
    }

    private var autoDXSelectedCount: Int {
        let ids = store.alertSettings.autoDXIDs
        return store.accounts.filter { ids.contains($0.id) }.count
    }

    private var autoSLSelectedCount: Int {
        let ids = store.alertSettings.autoSLIDs
        return slStore.accounts.filter { ids.contains($0.id) }.count
    }

    private var autoStatusText: String {
        guard store.alertSettings.autoScheduleEnabled else { return "未开启" }
        return "已开启 · 大熊 \(autoDXSelectedCount) · 石榴 \(autoSLSelectedCount)"
    }

    private var autoScheduleCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { autoExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(AppTheme.brand)
                    Text("命中后自动定时抢购")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 2)
                    Text(autoStatusText)
                        .font(.caption)
                        .foregroundStyle(store.alertSettings.autoScheduleEnabled ? AppTheme.state("success") : AppTheme.textHint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Image(systemName: autoExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)

            if autoExpanded {
                Toggle(isOn: autoScheduleEnabledBinding) {
                    Text("命中关键词后自动定时抢购")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                }
                .tint(AppTheme.brand)

                Text("关键词命中的商品会优先自动定时，并按开抢时间排序：大熊会对每个勾选账号先检测商品是否可抢，只把可抢的前 3 个自动定时，且不占每账号 2 个手动定时的上限；石榴 0 元抢购按整点偏移预约下一波，试用按开放时间自动申请。结果会发本机通知，并随关键词提醒一起推送到微信（需在 PushPlus 配置 token）。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if store.alertSettings.autoScheduleEnabled && !enabled {
                    Text("提示：上方「开启关键词提醒」未开启，不会自动扫描与定时。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("warn"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if store.alertSettings.autoScheduleEnabled && keywords.isEmpty {
                    Text("提示：还没有关键词，添加关键词后命中才会自动定时。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("warn"))
                        .fixedSize(horizontal: false, vertical: true)
                }

                autoDXSelector
                Divider()
                autoSLSelector
            }
        }
        .dxCard()
    }

    private var autoDXSelector: some View {
        let selected = store.alertSettings.autoDXIDs
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("大熊账号（已选 \(autoDXSelectedCount)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer(minLength: 2)
                Button("全选") {
                    var s = store.alertSettings
                    s.autoDXAccountIDs = store.accounts.map { $0.id.uuidString }
                    store.alertSettings = s
                    store.save()
                    logAutoSelection()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.brand)
                .buttonStyle(.plain)
                Button("清空") {
                    var s = store.alertSettings
                    s.autoDXAccountIDs = []
                    store.alertSettings = s
                    store.save()
                    logAutoSelection()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
                .buttonStyle(.plain)
            }
            if store.accounts.isEmpty {
                Text("暂无大熊账号（到大熊抢购页添加）")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            } else {
                ForEach(store.accounts) { acc in
                    let isSelected = selected.contains(acc.id)
                    let limit = store.grabLimit(accountID: acc.id)
                    let subtitle: String = {
                        if let limit = limit { return "近30天抢购受限至 \(limit.untilDateText) · 不参与" }
                        if !acc.hasSession { return "未登录 · 不参与" }
                        if acc.state.isActive { return "任务中 · 本轮跳过" }
                        return "已登录"
                    }()
                    autoAccountRow(title: store.displayName(acc),
                                   subtitle: subtitle,
                                   selected: isSelected,
                                   warning: limit != nil || !acc.hasSession) {
                        var s = store.alertSettings
                        let key = acc.id.uuidString
                        if let idx = s.autoDXAccountIDs.firstIndex(of: key) {
                            s.autoDXAccountIDs.remove(at: idx)
                        } else {
                            s.autoDXAccountIDs.append(key)
                        }
                        store.alertSettings = s
                        store.save()
                        logAutoSelection()
                    }
                }
            }
        }
    }

    private var autoSLSelector: some View {
        let selected = store.alertSettings.autoSLIDs
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("石榴账号（已选 \(autoSLSelectedCount)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer(minLength: 2)
                Button("全选") {
                    var s = store.alertSettings
                    s.autoSLAccountIDs = slStore.accounts.map { $0.id.uuidString }
                    store.alertSettings = s
                    store.save()
                    logAutoSelection()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.brand)
                .buttonStyle(.plain)
                Button("清空") {
                    var s = store.alertSettings
                    s.autoSLAccountIDs = []
                    store.alertSettings = s
                    store.save()
                    logAutoSelection()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
                .buttonStyle(.plain)
            }
            if slStore.accounts.isEmpty {
                Text("暂无石榴账号（到石榴抢购页添加）")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            } else {
                ForEach(slStore.accounts) { acc in
                    let isSelected = selected.contains(acc.id)
                    let subtitle: String = acc.isReady
                        ? (acc.hasPassword ? "已就绪" : "已就绪（未存密码，失效需手动重登）")
                        : "\(acc.statusText) · 不参与"
                    autoAccountRow(title: slStore.displayName(acc),
                                   subtitle: subtitle,
                                   selected: isSelected,
                                   warning: !acc.isReady) {
                        var s = store.alertSettings
                        let key = acc.id.uuidString
                        if let idx = s.autoSLAccountIDs.firstIndex(of: key) {
                            s.autoSLAccountIDs.remove(at: idx)
                        } else {
                            s.autoSLAccountIDs.append(key)
                        }
                        store.alertSettings = s
                        store.save()
                        logAutoSelection()
                    }
                }
            }
        }
    }

    private func autoAccountRow(title: String, subtitle: String, selected: Bool, warning: Bool,
                                onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.subheadline)
                    .foregroundStyle(selected ? AppTheme.brand : AppTheme.textHint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(warning ? AppTheme.state("warn") : AppTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if selected {
                    Text(warning ? "已选 · 不参与" : "参与")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(warning ? AppTheme.state("warn") : AppTheme.state("success"))
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func logAutoSelection() {
        let s = store.alertSettings
        let dxNames = store.accounts.filter { s.autoDXIDs.contains($0.id) }.map { store.displayName($0) }
        let slNames = slStore.accounts.filter { s.autoSLIDs.contains($0.id) }.map { slStore.displayName($0) }
        let dxText = dxNames.isEmpty ? "无" : dxNames.joined(separator: "、")
        let slText = slNames.isEmpty ? "无" : slNames.joined(separator: "、")
        store.logSystem("提醒", "自动定时参与账号已更新：大熊 [\(dxText)] · 石榴 [\(slText)]")
    }

    // MARK: - PushPlus

    private var pushplusCard: some View {
        let configured = !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    pushplusExpanded.toggle()
                    if !pushplusExpanded { editingToken = false }
                }
            } label: {
                HStack(spacing: 6) {
                    Text("PushPlus 推送加")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Text(configured ? "已配置" : "未配置")
                        .font(.caption)
                        .foregroundStyle(configured ? AppTheme.state("success") : AppTheme.textHint)
                    Image(systemName: pushplusExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)

            if pushplusExpanded {
                Text("微信扫码登录 pushplus.plus → 复制「一对一推送」的 token 粘贴到下面。配置后命中的商品会同步推送到微信；留空则只发本机通知。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if token.isEmpty || editingToken {
                    HStack(spacing: 8) {
                        TextField("粘贴 PushPlus token", text: tokenBinding)
                            .textFieldStyle(.plain)
                            .dxInput()
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)
                        if !token.isEmpty {
                            Button("完成") { editingToken = false }
                                .buttonStyle(DXOutlineButton(compact: true))
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(String(repeating: "*", count: min(max(token.count, 8), 24)))
                            .font(.subheadline.monospaced())
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .dxInput()
                        Button("修改") { editingToken = true }
                            .buttonStyle(DXOutlineButton(compact: true))
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        Task { await sendTestPush() }
                    } label: {
                        HStack(spacing: 6) {
                            if testing { ProgressView().controlSize(.small) }
                            Text(testing ? "发送中…" : "发送测试推送")
                        }
                    }
                    .buttonStyle(DXOutlineButton(compact: true))
                    .disabled(testing)

                    if configured {
                        Button("清空 token") {
                            var s = store.alertSettings
                            s.pushplusToken = ""
                            s.lastPushResult = ""
                            store.alertSettings = s
                            store.save()
                            pushMessage = ""
                            editingToken = false
                        }
                        .buttonStyle(DXSecondaryButton(compact: true))
                    }
                    Spacer(minLength: 0)
                }
                if !pushMessage.isEmpty {
                    Text(pushMessage)
                        .font(.caption)
                        .foregroundStyle(pushMessage.contains("成功") ? AppTheme.state("success") : AppTheme.state("error"))
                        .fixedSize(horizontal: false, vertical: true)
                } else if !store.alertSettings.lastPushResult.isEmpty {
                    Text("上次推送：\(store.alertSettings.lastPushResult)")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
                if let url = URL(string: "https://www.pushplus.plus/") {
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            Text("打开 pushplus.plus 获取 token")
                            Image(systemName: "arrow.up.right.square")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.brand)
                    }
                }
            }
        }
        .dxCard()
    }

    // MARK: - 订单巡检设置（可折叠）

    private var orderCheckCard: some View {
        let on = slStore.orderCheckEnabled
        let nextAt = SLConfig.nextOrderCheckAt(nowMs: DXClock.nowServerMs())
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { orderCheckExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bell.badge.fill")
                        .foregroundStyle(AppTheme.brand)
                    Text("订单巡检设置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Text(on ? "已开启" : "已关闭")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(on ? AppTheme.state("success") : AppTheme.textHint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((on ? AppTheme.state("success") : AppTheme.textHint).opacity(0.12))
                        .clipShape(Capsule())
                    Image(systemName: orderCheckExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)

            if orderCheckExpanded {
                HStack(spacing: 6) {
                    Text("开启待提交订单巡检")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { slStore.orderCheckEnabled },
                        set: { v in
                            slStore.orderCheckEnabled = v
                            slStore.save()
                            SLScheduler.shared.refreshOrderCheck()
                            store.logSystem("订单巡检", v ? "已开启待提交订单巡检（每天 08:25–21:25 每小时 25 分）" : "已关闭待提交订单巡检")
                        }
                    ))
                    .labelsHidden()
                    .tint(AppTheme.brand)
                    .scaleEffect(0.82)
                    .frame(width: 40)
                    .accessibilityLabel("订单巡检开关")
                }

                Text("每天 08:25–21:25 每小时 25 分自动巡检全部账号的待提交订单，发现后带商品图通知，点通知可直达领取页。关闭后不再自动巡检。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if on {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("下次巡检：\(SLConfig.clock(nextAt)) · 还有 \(SLConfig.countdown(nextAt - DXClock.nowServerMs()))")
                            .font(.caption)
                            .foregroundStyle(AppTheme.state("info"))
                            .monospacedDigit()
                    }
                } else {
                    Text("自动巡检已关闭，需要时可点下方「立即巡检」手动检查一次。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                }

                Button {
                    guard !orderChecking else { return }
                    orderChecking = true
                    Task { @MainActor in
                        await SLScheduler.shared.checkPendingOrders(force: true)
                        orderChecking = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if orderChecking { ProgressView().tint(AppTheme.brand) }
                        Text(orderChecking ? "正在巡检…" : "立即巡检")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DXOutlineButton())
                .disabled(orderChecking)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dxCard()
    }

    // MARK: - 系统日志

    /// 过滤掉历史版本遗留的签名 / 容器 / 进程等技术诊断行，界面只展示用户能看懂的内容
    private static func isUserReadableLog(_ line: LogLine) -> Bool {
        let t = line.text
        let technical = ["pid ", "app group", "group.c24165", "group.com.qianggou",
                         "bundleid", "mobileprovision", "providerconfiguration",
                         "10.8.0.0", "reason=", "系统 vpn 配置清单", "dx_run.log",
                         "sl_run.log", "system.log", "日志通道", "signing", "entitlement"]
        for kw in technical where t.localizedCaseInsensitiveContains(kw) { return false }
        return true
    }

    private var systemLogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(systemLogExpanded ? "系统日志 ▾" : "系统日志 ▴") {
                    withAnimation { systemLogExpanded.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Button("清空") { store.clearSystemLogs() }
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
            .dxSortableHeader()
            if systemLogExpanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if store.systemLogs.isEmpty {
                                Text("暂无系统日志。关键词提醒检测、PushPlus 推送与前后台保活状态会记录在这里。")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textHint)
                            } else {
                                ForEach(store.systemLogs.filter(Self.isUserReadableLog)) { line in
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
                    .frame(height: 200)
                    .background(AppTheme.logBG)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .defaultScrollAnchor(.bottom)
                    .onAppear {
                        guard let last = store.systemLogs.last else { return }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            withAnimation(.none) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: store.systemLogs.last?.id) { _, _ in
                        if let last = store.systemLogs.last {
                            withAnimation(.none) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .dxCard()
    }

    // MARK: - 检测状态

    // MARK: - 后台保活（多通道）

    /// 折叠状态显示当前运行的保活渠道（三选一）
    private var keepAliveStatusBadge: (text: String, ok: Bool) {
        let ka = DXKeepAlive.shared
        let vpn = DXVPNTunnelManager.shared
        switch DXKeepAliveChannel.current {
        case .off:
            return ("未开启", false)
        case .audio:
            let on = ka.isActive && ka.isPlaying
            return ("低音量音频 · \(on ? "运行中" : "待命")", on)
        case .location:
            let on = ka.location.isRunning
            return ("后台定位 · \(on ? "运行中" : "待命")", on)
        case .vpn:
            let on = vpn.status == .connected
            let label = vpn.busy ? "正在开启…" : vpn.statusText
            return ("VPN 通道 · \(label)", on)
        }
    }

    private var keepAliveCard: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let ka = DXKeepAlive.shared
            let vpn = DXVPNTunnelManager.shared
            let badge = keepAliveStatusBadge
            let current = DXKeepAliveChannel.current
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { keepAliveExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(AppTheme.brand)
                        Text("后台保活（三选一）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer(minLength: 2)
                        if !keepAliveExpanded {
                            Text(badge.text)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(badge.ok ? AppTheme.state("success") : AppTheme.textHint)
                                .lineLimit(1)
                        }
                        Image(systemName: keepAliveExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.textHint)
                    }
                    .contentShape(Rectangle())
                    .dxSortableHeader()
                }
                .buttonStyle(.plain)

                if keepAliveExpanded {
                    keepAliveRow(icon: "speaker.wave.2.fill",
                                 title: "低音量音频",
                                 state: current == .audio ? ka.audioStateText : "已关闭",
                                 ok: current == .audio && ka.isActive && ka.isPlaying,
                                 toggle: Binding(
                                    get: { current == .audio },
                                    set: { on in
                                        Task { await DXKeepAlive.selectChannel(on ? .audio : .off) }
                                    }
                                 ),
                                 toggleLabel: "音频保活开关")
                    keepAliveRow(icon: "location.fill",
                                 title: "后台定位（始终允许）",
                                 state: current == .location ? ka.location.statusText : "已关闭",
                                 ok: current == .location && ka.location.isRunning,
                                 toggle: Binding(
                                    get: { current == .location },
                                    set: { on in
                                        Task { await DXKeepAlive.selectChannel(on ? .location : .off) }
                                    }
                                 ),
                                 toggleLabel: "后台定位保活开关")
                    keepAliveRow(icon: "lock.shield.fill",
                                 title: "VPN 通道定时任务",
                                 state: current == .vpn ? (vpn.busy ? "正在处理…" : vpn.statusText) : "已关闭",
                                 ok: current == .vpn && vpn.status == .connected,
                                 toggle: Binding(
                                    get: { current == .vpn && (vpn.isTakeoverConnected || vpn.busy) },
                                    set: { on in
                                        Task { await DXKeepAlive.selectChannel(on ? .vpn : .off) }
                                    }
                                 ),
                                 toggleLabel: "VPN 通道定时任务开关")
                    if current == .vpn {
                        if !vpn.isExtensionEmbedded {
                            vpnHint("⚠ 当前安装包未包含后台隧道扩展，请使用完整版本安装包。")
                        } else if !DXShared.isAppGroupAvailable {
                            vpnHint("⚠ 当前签名未授予 App Group 共享权限，VPN 通道无法与隧道扩展共享数据；请用支持 App Group 的证书重新签名安装，或改用「低音量音频 / 后台定位」保活。")
                        } else if vpn.status != .connected && !vpn.busy {
                            vpnHint("VPN 通道未连接：请在系统「设置 → VPN」中允许「抢购助手定时任务隧道」，或关闭其他 VPN 后重试。")
                        } else {
                            vpnHint("VPN 通道运行中：定时任务由系统扩展接管，上划关闭主 App 后仍会准点执行。")
                        }
                    }
                    if !vpn.lastError.isEmpty {
                        Text(vpn.lastError)
                            .font(.caption2)
                            .foregroundStyle(AppTheme.state("error"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("三条通道三选一，开启任一通道会自动关闭其余两条。VPN 通道由系统扩展接管定时，上划关闭主 App 仍会继续运行；音频 / 定位在上划彻底关闭 App 后会被系统终止，仅靠提醒点击补抢。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("授权保活权限") { DXKeepAlive.shared.requestPermissions() }
                            .buttonStyle(DXOutlineButton(compact: true))
                            .disabled(current != .location)
                            .opacity(current == .location ? 1 : 0.42)
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(DXOutlineButton(compact: true))
                        Spacer(minLength: 0)
                    }
                }
            }
            .dxCard()
            .id("keepAlive")
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(highlightKeepAlive ? AppTheme.brand : Color.clear, lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .onAppear {
                Task { await DXVPNTunnelManager.shared.syncFromPreferences() }
            }
        }
    }

    private func vpnHint(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(AppTheme.state("info"))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func keepAliveRow(icon: String, title: String, state: String, ok: Bool,
                              toggle: Binding<Bool>? = nil, toggleLabel: String = "") -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(ok ? AppTheme.state("success") : AppTheme.textHint)
                .frame(width: 16)
            if let toggle {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(state)
                        .font(.caption2)
                        .foregroundStyle(ok ? AppTheme.state("success") : AppTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: toggle)
                    .labelsHidden()
                    .tint(AppTheme.brand)
                    .scaleEffect(0.76)
                    .frame(width: 38)
                    .accessibilityLabel(toggleLabel.isEmpty ? title : toggleLabel)
            } else {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer(minLength: 4)
                Text(state)
                    .font(.caption2)
                    .foregroundStyle(ok ? AppTheme.state("success") : AppTheme.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var statusNextCheckView: some View {
        if !enabled {
            Text("关键词提醒已关闭，不会自动检测。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
        } else if keywords.isEmpty {
            Text("添加关键词后会自动开始检测。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
        } else {
            let nextAt = alerts.nextCheckAt
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let left = nextAt - DXClock.nowServerMs()
                if nextAt > 0 && left > 0 {
                    Text("下次检测：\(DXConfig.formatDateTime(nextAt)) · 还有 \(DXConfig.countdown(left))")
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("info"))
                } else {
                    Text("等待开始检测…")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                }
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { statusExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("检测状态")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    if alerts.checking {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    if alerts.checking {
                        Text("检测中…").font(.caption).foregroundStyle(AppTheme.textSecondary)
                    }
                    Image(systemName: statusExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.textHint)
                }
                .contentShape(Rectangle())
                .dxSortableHeader()
            }
            .buttonStyle(.plain)

            if !statusExpanded {
                statusNextCheckView
            }

            if statusExpanded {
                statusNextCheckView

                if store.alertSettings.lastCheckAt > 0 {
                    Text("上次检测：\(DXConfig.formatDateTime(store.alertSettings.lastCheckAt))")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                    if !store.alertSettings.lastCheckSummary.isEmpty {
                        Text(store.alertSettings.lastCheckSummary)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }

                if !store.alertSettings.lastMatches.isEmpty {
                    Divider()
                    Text("上次命中 \(store.alertSettings.lastMatches.count) 个商品（大熊 / 石榴共用关键词）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    ForEach(Array(store.alertSettings.lastMatches.prefix(10))) { m in
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.title)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textPrimary)
                                    .lineLimit(2)
                                Text("\(m.startAtMs > 0 ? DXConfig.formatProductStart(m.startAtMs) + " 开始" : "开始时间待定") · 命中「\(m.keyword)」")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.textHint)
                            }
                            Spacer(minLength: 2)
                        }
                    }
                }

                Button {
                    Task { await alerts.performCheck(manual: true) }
                } label: {
                    HStack(spacing: 6) {
                        if alerts.checking { ProgressView().tint(.white) }
                        Text(alerts.checking ? "正在检测…" : "立即检测")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DXPrimaryButton())
                .disabled(alerts.checking)

                if !alerts.toast.isEmpty {
                    Text(alerts.toast)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("提示：手动「立即检测」会立即检测并把当前命中的商品重新通知一次（不受“已提醒过”限制），同时从本次检测时刻起重新计算下次检测时间。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .dxCard()
    }

    // MARK: - 动作

    private func addKeyword() {
        let parts = newKeyword
            .components(separatedBy: CharacterSet(charactersIn: ",，、;；\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return }
        var s = store.alertSettings
        let existing = Set(s.cleanedKeywords.map { $0.lowercased() })
        var added = 0
        for p in parts {
            let lower = p.lowercased()
            if existing.contains(lower) { continue }
            if s.keywords.contains(where: { $0.lowercased() == lower }) { continue }
            s.keywords.append(p)
            added += 1
        }
        s.keywords = s.cleanedKeywords
        store.alertSettings = s
        store.save()
        newKeyword = ""
        if added > 0 {
            store.logSystem("提醒", "已添加关键词（共 \(s.cleanedKeywords.count) 个）：\(s.cleanedKeywords.joined(separator: "、"))")
            alerts.restart()
            DXScheduler.shared.syncKeepAlive()
            Task { await alerts.checkIfDue() }
        }
    }

    private func removeKeyword(_ kw: String) {
        var s = store.alertSettings
        s.keywords.removeAll { $0.lowercased() == kw.lowercased() }
        s.keywords = s.cleanedKeywords
        store.alertSettings = s
        store.save()
        store.logSystem("提醒", "已删除关键词：\(kw)（剩余 \(s.cleanedKeywords.count) 个）")
        alerts.restart()
        DXScheduler.shared.syncKeepAlive()
    }

    private func sendTestPush() async {
        let t = store.alertSettings.pushplusToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            pushMessage = "请先填写 PushPlus token"
            return
        }
        testing = true
        pushMessage = ""
        let res = await DXPushPlus.send(
            token: t,
            title: "抢购助手 · PushPlus 测试推送",
            content: "PushPlus 推送配置成功！\n大熊抢购 / 石榴抢购的关键词商品命中时会通过这里提醒你。\n发送时间：\(DXConfig.formatDateTime(DXClock.shared.nowServerMs()))"
        )
        testing = false
        pushMessage = res.ok ? "测试推送成功：\(res.message)，请到微信查看" : "测试推送失败：\(res.message)"
        var s = store.alertSettings
        s.lastPushAt = DXClock.shared.nowServerMs()
        s.lastPushResult = res.ok ? "推送成功：\(res.message)" : "推送失败：\(res.message)"
        store.alertSettings = s
        store.save()
        store.logSystem("提醒", "PushPlus 测试推送\(res.ok ? "成功" : "失败")：\(res.message)")
    }
}

/// 流式布局：子视图按自身宽度从左到右排列，放不下自动换行
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        let width = maxWidth.isFinite ? maxWidth : maxX
        return CGSize(width: width, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var lineHeight: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.minX + maxWidth {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

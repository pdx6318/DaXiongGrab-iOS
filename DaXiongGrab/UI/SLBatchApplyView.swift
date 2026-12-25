import SwiftUI

private enum SLBatchScopeMode: String, CaseIterable, Identifiable {
    case catalog
    case range
    var id: String { rawValue }
    var title: String {
        switch self {
        case .catalog: return "缓存全部商品"
        case .range: return "起始 ID 扫描"
        }
    }
}

/// 隐藏功能：石榴批量试用申请独立页（长按「石榴抢购」首页的「空闲中」状态卡进入）
/// 栏目均可折叠；支持缓存全部商品过滤后一键申请，或按起始 ID 扫描；日志固定高度可滚动、最新在上、可清空。
struct SLBatchApplyView: View {
    @Bindable private var store = SLStore.shared
    @Environment(\.dismiss) private var dismiss

    @AppStorage("sl_batch_intro_collapsed") private var introCollapsed = true
    @AppStorage("sl_batch_scope_collapsed") private var scopeCollapsed = false
    @AppStorage("sl_batch_keyword_collapsed") private var keywordCollapsed = true
    @AppStorage("sl_batch_account_collapsed") private var accountCollapsed = false
    @AppStorage("sl_batch_action_collapsed") private var actionCollapsed = false
    @AppStorage("sl_batch_log_collapsed") private var logCollapsed = false

    @State private var mode: SLBatchScopeMode = .catalog
    @State private var startIDText = ""
    @State private var descending = true
    @State private var countText = "450"
    @State private var maxApplyText = "0"
    @State private var minPriceText = "5"
    @State private var keywordsText = SLBatchDefaults.keywordText
    @State private var cookieText = ""
    @State private var pastedAccounts: [SLBatchAccount] = []
    @State private var selectedAppIDs: Set<UUID> = []
    @State private var selectedPastedIDs: Set<UUID> = []
    @State private var catalogHint = ""
    @State private var parseHint = ""
    @State private var formError = ""
    @State private var running = false
    @State private var refreshing = false
    @State private var filtering = false
    @State private var filterStatus = ""
    @State private var lastFilter: SLBatchFilterResult?
    @State private var summary = SLBatchSummary()
    @State private var workTask: Task<Void, Never>?
    @State private var filterTask: Task<Void, Never>?
    @State private var refreshTask: Task<Void, Never>?

    private var appAccounts: [SLAccount] {
        store.accounts.filter { $0.hasSession && $0.serverId > 0 }
    }

    private var selectedAccounts: [SLBatchAccount] {
        var out: [SLBatchAccount] = appAccounts
            .filter { selectedAppIDs.contains($0.id) }
            .map { SLBatchAccount(name: store.displayName($0), serverId: $0.serverId, session: $0.session, fromApp: true) }
        out.append(contentsOf: pastedAccounts.filter { selectedPastedIDs.contains($0.id) })
        return out
    }

    private var batchLogs: [SLLogLine] {
        Array(store.logs.filter { $0.account == "批量" }.suffix(200).reversed())
    }

    private var keywordCount: Int {
        SLBatchAccountParser.splitKeywords(keywordsText).count
    }

    private var scopeSubtitle: String {
        if refreshing { return "刷新缓存中…" }
        if filtering { return filterStatus.isEmpty ? "过滤中…" : filterStatus }
        switch mode {
        case .catalog:
            let able = lastFilter?.eligible.count ?? 0
            return "缓存 \(store.catalogIDs.count) 件 · 可申请 \(able) 个"
        case .range:
            return "起始 \(startIDText.isEmpty ? "-" : startIDText) · 扫描 \(countText) 个"
        }
    }

    private var actionSubtitle: String {
        if running { return "运行中…" }
        guard summary.scanned > 0 else { return "" }
        return "可申请 \(summary.eligible) · 成功 \(summary.succeeded) · 失败 \(summary.failed)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                introCard
                scopeCard
                keywordCard
                accountCard
                actionCard
                logCard
            }
            .padding()
        }
        .background(AppTheme.bg)
        .navigationTitle("批量试用申请")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if startIDText.isEmpty { startIDText = String(store.newestCatalogID) }
            if selectedAppIDs.isEmpty {
                selectedAppIDs = Set(appAccounts.map { $0.id })
            }
            if catalogHint.isEmpty {
                catalogHint = catalogHintText
            }
        }
        .onDisappear {
            workTask?.cancel()
            filterTask?.cancel()
            refreshTask?.cancel()
        }
    }

    private var catalogHintText: String {
        if store.catalogUpdatedAt > 0 {
            return "缓存 \(store.catalogIDs.count) 件 · 更新于 \(SLConfig.clock(store.catalogUpdatedAt))"
        }
        return "尚未缓存，点「刷新」读取试用与 0 元全部商品"
    }

    // MARK: - 折叠栏目

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            BatchSectionHeader(title: "隐藏功能 · 批量试用申请", subtitle: "", collapsed: $introCollapsed)
            if !introCollapsed {
                Text("「缓存全部商品」会读取试用专区与 0 元全部商品，按价格、屏蔽词、库存、试用名额与是否已申请过滤出可申请商品，再一键批量提交给所选账号；也可以切回「起始 ID 扫描」逐个检查。全过程写入石榴运行日志。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .dxCard()
    }

    private var scopeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            BatchSectionHeader(title: "申请范围", subtitle: scopeSubtitle, collapsed: $scopeCollapsed)
            if !scopeCollapsed {
                Picker("申请范围", selection: $mode) {
                    ForEach(SLBatchScopeMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(running || filtering || refreshing)

                if mode == .catalog {
                    HStack(alignment: .center, spacing: 8) {
                        Text(catalogHint.isEmpty ? catalogHintText : catalogHint)
                            .font(.caption2)
                            .foregroundStyle(AppTheme.textHint)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("刷新缓存") { refreshCatalog() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(DXOutlineButton(compact: true))
                            .disabled(running || filtering || refreshing)
                    }

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最多申请（0=全部可申请）")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                            TextField("0", text: $maxApplyText)
                                .keyboardType(.numberPad)
                                .dxInput(monospaced: true)
                                .disabled(running)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最低价格（元）")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                            TextField("5", text: $minPriceText)
                                .keyboardType(.decimalPad)
                                .dxInput(monospaced: true)
                                .disabled(running)
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            runFilterPreview()
                        } label: {
                            HStack(spacing: 5) {
                                if filtering {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "line.3.horizontal.decrease.circle")
                                }
                                Text(filtering ? "过滤中…" : "仅过滤可申请（不提交）")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DXOutlineButton(compact: true))
                        .disabled(running || filtering || refreshing)
                    }

                    if filtering || !filterStatus.isEmpty {
                        if filtering {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(filterStatus.isEmpty ? "正在过滤…" : filterStatus)
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.state("info"))
                                    .lineLimit(2)
                            }
                        } else {
                            Text("过滤结果：\(filterStatus)")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.state("info"))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let f = lastFilter, !f.eligible.isEmpty {
                        FilterEligiblePreview(items: f.eligible)
                    }

                    Text("无需填写起始 ID：直接读取试用与 0 元全部商品，按标题屏蔽词、最低价、库存、名额与是否已申请过滤；标题包含任一屏蔽词即跳过。默认屏蔽词已按参考脚本全部加入，可在下方「关键词屏蔽」里折叠查看或增删。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 8) {
                        Text("起始 ID")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(width: 58, alignment: .leading)
                        TextField("商品缓存最新 ID", text: $startIDText)
                            .keyboardType(.numberPad)
                            .dxInput(monospaced: true)
                            .disabled(running)
                        Button("刷新缓存") { refreshCatalog() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(DXOutlineButton(compact: true))
                            .disabled(running || filtering || refreshing)
                    }

                    Text(catalogHint.isEmpty ? catalogHintText : catalogHint)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)

                    Picker("推进方向", selection: $descending) {
                        Text("递减（向较早 ID）").tag(true)
                        Text("递增（向更新 ID）").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .disabled(running)

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("扫描 ID 个数").font(.caption).foregroundStyle(AppTheme.textSecondary)
                            TextField("450", text: $countText)
                                .keyboardType(.numberPad)
                                .dxInput(monospaced: true)
                                .disabled(running)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最低价格（元）").font(.caption).foregroundStyle(AppTheme.textSecondary)
                            TextField("5", text: $minPriceText)
                                .keyboardType(.decimalPad)
                                .dxInput(monospaced: true)
                                .disabled(running)
                        }
                    }
                    Text("共扫描设定个数的活动 ID；价格低于下限、屏蔽命中、库存为 0、非试用或已申请过的会自动跳过。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .dxCard()
    }

    private var keywordCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            BatchSectionHeader(title: "关键词屏蔽",
                               subtitle: "\(keywordCount) 个屏蔽词",
                               collapsed: $keywordCollapsed)
            if !keywordCollapsed {
                HStack(spacing: 12) {
                    Spacer()
                    Button("恢复默认") { keywordsText = SLBatchDefaults.keywordText }
                        .font(.caption)
                        .foregroundStyle(AppTheme.brand)
                    Button("清空") { keywordsText = "" }
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                }
                TextEditor(text: $keywordsText)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 76, maxHeight: 140)
                    .background(AppTheme.logBG)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10).stroke(AppTheme.inputStroke, lineWidth: 1)
                    }
                    .disabled(running)
                Text("用逗号、空格或换行分隔；标题包含任一关键词即跳过，不区分大小写。当前 \(keywordCount) 个屏蔽词。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .dxCard()
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            BatchSectionHeader(title: "申请账号",
                               subtitle: "\(selectedAccounts.count) 个已选",
                               collapsed: $accountCollapsed)
            if !accountCollapsed {
                if !appAccounts.isEmpty {
                    HStack {
                        Text("App 已登录账号")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textSecondary)
                        Spacer()
                        Button(selectedAppIDs.count == appAccounts.count ? "取消全选" : "全选") {
                            selectedAppIDs = selectedAppIDs.count == appAccounts.count ? [] : Set(appAccounts.map { $0.id })
                        }
                        .font(.caption)
                        .foregroundStyle(AppTheme.brand)
                    }
                    ForEach(appAccounts) { acc in
                        Toggle(isOn: Binding(
                            get: { selectedAppIDs.contains(acc.id) },
                            set: { on in
                                if on { selectedAppIDs.insert(acc.id) } else { selectedAppIDs.remove(acc.id) }
                            }
                        )) {
                            Text("\(store.displayName(acc))（\(acc.serverId)）")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .tint(AppTheme.brand)
                        .disabled(running)
                    }
                }

                Divider().overlay(AppTheme.inputStroke)

                HStack {
                    Text("粘贴 Cookie / 批量 ID")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Button("解析") { parseCookies() }
                        .font(.caption.weight(.medium))
                        .buttonStyle(DXOutlineButton(compact: true))
                        .disabled(running || cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                TextEditor(text: $cookieText)
                    .font(.caption.monospaced())
                    .foregroundStyle(AppTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 84, maxHeight: 160)
                    .background(AppTheme.logBG)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10).stroke(AppTheme.inputStroke, lineWidth: 1)
                    }
                    .disabled(running)
                Text("支持整段 JS accounts 数组、JSON 数组，或每行一个用户 ID / id 与 PHPSESSID。平台按用户 ID 即可提交，PHPSESSID 留空会自动伪造。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)

                if !parseHint.isEmpty {
                    Text(parseHint)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.state("info"))
                }

                if !pastedAccounts.isEmpty {
                    HStack(spacing: 10) {
                        Text("解析出 \(pastedAccounts.count) 个账号，已选 \(selectedPastedIDs.count) 个")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.textSecondary)
                        Spacer()
                        Button(selectedPastedIDs.count == pastedAccounts.count ? "取消全选" : "全选") {
                            selectedPastedIDs = selectedPastedIDs.count == pastedAccounts.count ? [] : Set(pastedAccounts.map { $0.id })
                        }
                        .font(.caption2)
                        .foregroundStyle(AppTheme.brand)
                        Button("清空") {
                            pastedAccounts = []
                            selectedPastedIDs = []
                            cookieText = ""
                            parseHint = ""
                        }
                        .font(.caption2)
                        .foregroundStyle(AppTheme.state("error"))
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(pastedAccounts) { acc in
                                Toggle(isOn: Binding(
                                    get: { selectedPastedIDs.contains(acc.id) },
                                    set: { on in
                                        if on { selectedPastedIDs.insert(acc.id) } else { selectedPastedIDs.remove(acc.id) }
                                    }
                                )) {
                                    Text("\(acc.label)\(acc.session.count >= 24 ? " · Cookie 已填" : " · 伪造会话")")
                                        .font(.caption2)
                                        .foregroundStyle(AppTheme.textPrimary)
                                        .lineLimit(1)
                                }
                                .tint(AppTheme.brand)
                                .disabled(running)
                            }
                        }
                    }
                    .frame(maxHeight: 132)
                }
            }
        }
        .dxCard()
    }

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            BatchSectionHeader(title: "一键批量申请",
                               subtitle: actionSubtitle,
                               collapsed: $actionCollapsed)
            if !actionCollapsed {
                if !formError.isEmpty {
                    Text(formError)
                        .font(.caption)
                        .foregroundStyle(AppTheme.state("error"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    if running {
                        Button {
                            workTask?.cancel()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "stop.circle.fill")
                                Text("停止申请")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DXOutlineButton())
                    } else {
                        Button {
                            start()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "paperplane.fill")
                                Text(mode == .catalog ? "一键申请全部可申请商品" : "开始批量申请")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DXPrimaryButton())
                        .disabled(refreshing || filtering)
                    }
                }
                if running || summary.scanned > 0 {
                    Text("扫描 \(summary.scanned) 个 · 可申请 \(summary.eligible) 个 · 成功 \(summary.succeeded) 次 · 失败 \(summary.failed) 次\(summary.cancelled ? " · 已停止" : "")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                }
                if mode == .catalog {
                    Text(running ? "正在刷新列表 → 过滤可申请 → 批量提交；可随时停止。" : "点击后会先刷新缓存并过滤出当前可申请商品，再按设定数量批量提交给所选账号。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .dxCard()
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BatchSectionHeader(title: "批量申请日志",
                                   subtitle: "\(batchLogs.count) 条",
                                   collapsed: $logCollapsed)
                Button("清空") {
                    store.clearBatchLogs()
                }
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .disabled(batchLogs.isEmpty)
            }
            if !logCollapsed {
                if batchLogs.isEmpty {
                    Text("开始后这里会实时显示过滤统计、可申请商品与每个账号的提交结果，同时写入石榴运行日志。")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(batchLogs) { line in
                                Text("\(line.stamp)  \(line.text)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(AppTheme.logText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: 220)
                    .background(AppTheme.logBG)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                Text("最新日志在最上面，可上下滚动；「清空」只清除批量申请日志，不影响各账号常规日志。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .dxCard()
    }

    // MARK: - 动作

    private func refreshCatalog() {
        guard !refreshing, !running, !filtering else { return }
        refreshing = true
        formError = ""
        let probe: SLBatchAccount = selectedAccounts.first
            ?? appAccounts.first.map {
                SLBatchAccount(name: store.displayName($0), serverId: $0.serverId, session: $0.session, fromApp: true)
            }
            ?? SLBatchAccount(name: "", serverId: 0, session: "", fromApp: false)
        let session = probe.session.isEmpty ? nil : probe.session
        refreshTask = Task { @MainActor in
            defer { self.refreshing = false }
            let fetch = await SLBatchCatalogFetcher.fetchAll(session: session, userId: probe.serverId)
            if fetch.items.isEmpty {
                self.catalogHint = "刷新失败：\(fetch.warnings.joined(separator: "；"))，请检查网络或先添加一个石榴账号"
                return
            }
            self.store.replaceCatalogIDs(fetch.items.map { $0.id })
            self.startIDText = String(self.store.newestCatalogID)
            let trial = fetch.items.filter { $0.fromTrial }.count
            var hint = "已缓存全部商品 \(fetch.items.count) 件（试用 \(trial) · 0元 \(fetch.items.count - trial)）· \(SLConfig.clock(self.store.catalogUpdatedAt))"
            if !fetch.warnings.isEmpty { hint += "；部分失败：\(fetch.warnings.joined(separator: "；"))" }
            self.catalogHint = hint
            self.store.log("批量", "刷新全部商品缓存：试用 \(trial) 件、0元 \(fetch.items.count - trial) 件，共 \(fetch.items.count) 件")
        }
    }

    private func runFilterPreview() {
        guard !running, !filtering, !refreshing else { return }
        formError = ""
        let price = Double(minPriceText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard price >= 0 else {
            formError = "最低价格不能为负数"
            return
        }
        guard let probe = selectedAccounts.first else {
            formError = "请至少勾选一个账号，或粘贴并解析批量 ID / Cookie"
            return
        }
        let kws = SLBatchAccountParser.splitKeywords(keywordsText)
        filtering = true
        lastFilter = nil
        filterStatus = "读取全部商品列表…"
        filterTask = Task { @MainActor in
            defer { self.filtering = false }
            let fetch = await SLBatchCatalogFetcher.fetchAll(session: probe.session, userId: probe.serverId)
            for w in fetch.warnings { self.store.log("批量", "⚠ \(w)") }
            guard !fetch.items.isEmpty else {
                self.filterStatus = "读取失败：\(fetch.warnings.joined(separator: "；"))"
                self.formError = self.filterStatus
                return
            }
            self.store.replaceCatalogIDs(fetch.items.map { $0.id })
            self.startIDText = String(self.store.newestCatalogID)
            self.catalogHint = "缓存 \(fetch.items.count) 件 · 更新于 \(SLConfig.clock(self.store.catalogUpdatedAt))"
            self.filterStatus = "正在过滤 \(fetch.items.count) 件商品…"
            let result = await SLBatchEngine.filterCatalog(
                items: fetch.items,
                minPrice: price,
                keywords: kws,
                probeSession: probe.session,
                probeUserId: probe.serverId,
                concurrency: 6,
                onCheck: { done, total in
                    self.filterStatus = "校验详情 \(done)/\(total)…"
                },
                log: { account, text in
                    self.store.log(account, text)
                }
            )
            self.lastFilter = result
            self.filterStatus = result.summaryLine
            self.store.log("批量", "仅过滤：\(result.summaryLine)")
            for e in result.eligible.prefix(30) {
                self.store.log("批量", "可申请 ID \(e.activityId) 《\(e.title)》 \(e.priceText)")
            }
            if result.eligible.count > 30 {
                self.store.log("批量", "…共 \(result.eligible.count) 个可申请商品（日志仅列前 30 个）")
            }
        }
    }

    private func parseCookies() {
        let parsed = SLBatchAccountParser.parse(cookieText)
        pastedAccounts = parsed
        selectedPastedIDs = Set(parsed.map { $0.id })
        parseHint = parsed.isEmpty
            ? "未解析出有效用户 ID，请检查粘贴内容（至少要包含 id 数字）"
            : "已解析 \(parsed.count) 个账号（按用户 ID 去重），已全部勾选；缺 PHPSESSID 的会自动伪造"
    }

    private func start() {
        formError = ""
        let price = Double(minPriceText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard price >= 0 else {
            formError = "最低价格不能为负数"
            return
        }
        let accounts = selectedAccounts
        guard !accounts.isEmpty else {
            formError = "请至少勾选一个 App 账号，或粘贴并解析批量 ID / Cookie"
            return
        }
        let kws = SLBatchAccountParser.splitKeywords(keywordsText)

        switch mode {
        case .catalog:
            let rawMax = maxApplyText.trimmingCharacters(in: .whitespacesAndNewlines)
            let maxApply = rawMax.isEmpty ? 0 : (Int(rawMax) ?? -1)
            guard maxApply >= 0, maxApply <= 2000 else {
                formError = "最多申请数量需在 0～2000 之间（0 表示全部可申请）"
                return
            }
            running = true
            summary = SLBatchSummary()
            lastFilter = nil
            filterStatus = "准备读取全部商品…"
            store.log("批量", "一键申请开始：缓存全部商品过滤\(maxApply > 0 ? "，最多申请 \(maxApply) 个" : "，全部可申请")；最低价 ¥\(Int(price))，屏蔽词 \(kws.count) 个，账号 \(accounts.count) 个")
            workTask = Task { @MainActor in
                let result = await SLBatchEngine.runCatalog(
                    accounts: accounts,
                    minPrice: price,
                    keywords: kws,
                    maxApply: maxApply,
                    concurrency: 5,
                    onProgress: { text in
                        self.filterStatus = text
                    },
                    onCatalog: { ids in
                        self.store.replaceCatalogIDs(ids)
                        self.startIDText = String(self.store.newestCatalogID)
                        self.catalogHint = "缓存 \(ids.count) 件 · 更新于 \(SLConfig.clock(self.store.catalogUpdatedAt))"
                    },
                    log: { account, text in
                        self.store.log(account, text)
                    }
                )
                self.summary = result
                self.running = false
                self.filterStatus = result.scanned > 0
                    ? "本次过滤 \(result.scanned) 件，可申请 \(result.eligible) 个"
                    : ""
                self.store.log("批量", "结束：扫描 \(result.scanned) 个，可申请 \(result.eligible) 个，成功 \(result.succeeded) 次，失败 \(result.failed) 次\(result.cancelled ? "（已手动停止）" : "")")
            }

        case .range:
            guard let startID = Int64(startIDText.trimmingCharacters(in: .whitespacesAndNewlines)), startID > 0 else {
                formError = "请填写有效的起始 ID（可点「刷新缓存」自动获取）"
                return
            }
            guard let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)), (1...2000).contains(count) else {
                formError = "扫描 ID 个数需在 1～2000 之间"
                return
            }
            let config = SLBatchConfig(startID: startID,
                                       descending: descending,
                                       count: count,
                                       minPrice: price,
                                       keywords: kws,
                                       accounts: accounts)
            running = true
            summary = SLBatchSummary()
            store.log("批量", "开始：ID \(startID) 起\(descending ? "递减" : "递增") \(count) 个，最低价 ¥\(Int(price))，屏蔽词 \(kws.count) 个，账号 \(accounts.count) 个")
            workTask = Task { @MainActor in
                let result = await SLBatchEngine.run(config) { account, text in
                    self.store.log(account, text)
                }
                self.summary = result
                self.running = false
                self.store.log("批量", "结束：扫描 \(result.scanned) 个，可申请 \(result.eligible) 个，成功 \(result.succeeded) 次，失败 \(result.failed) 次\(result.cancelled ? "（已手动停止）" : "")")
            }
        }
    }
}

/// 可折叠栏目标题栏
private struct BatchSectionHeader: View {
    let title: String
    let subtitle: String
    @Binding var collapsed: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { collapsed.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.textHint)
                    .frame(width: 12)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 过滤结果预览（最多展示 5 个可申请商品）
private struct FilterEligiblePreview: View {
    let items: [SLBatchEligible]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(items.prefix(5)) { e in
                Text("• ID \(e.activityId) 《\(e.title)》 \(e.priceText)")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
            }
            if items.count > 5 {
                Text("… 共 \(items.count) 个可申请（日志中列出前 30 个）")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(AppTheme.logBG)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

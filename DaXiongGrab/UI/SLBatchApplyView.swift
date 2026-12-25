import SwiftUI

/// 隐藏功能：石榴批量试用申请独立页（长按「石榴抢购」首页的「空闲中」状态卡进入）
/// 起始 ID 默认取「全部商品」缓存中最新 ID，支持关键词屏蔽、App 账号或粘贴 Cookie / 批量 ID。
struct SLBatchApplyView: View {
    @Bindable private var store = SLStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var startIDText = ""
    @State private var descending = true
    @State private var countText = "450"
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
    @State private var summary = SLBatchSummary()
    @State private var workTask: Task<Void, Never>?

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
        store.logs.filter { $0.account == "批量" }.suffix(120).reversed()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                introCard
                rangeCard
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
            if store.catalogUpdatedAt > 0 {
                catalogHint = "缓存 \(store.catalogIDs.count) 件 · 更新于 \(SLConfig.clock(store.catalogUpdatedAt))"
            }
        }
        .onDisappear { workTask?.cancel() }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.down.right.fill")
                    .foregroundStyle(AppTheme.brand)
                Text("隐藏功能 · 批量试用申请")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Text("从「全部商品」缓存的最新活动 ID 开始逐个推进，逐条校验价格、库存、名额与屏蔽词，命中可申请商品就同时提交给所选账号。全过程写入石榴运行日志。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var rangeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("起始 ID 与数量")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)

            HStack(spacing: 8) {
                Text("起始 ID")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.textSecondary)
                    .frame(width: 62, alignment: .leading)
                TextField("商品缓存最新 ID", text: $startIDText)
                    .keyboardType(.numberPad)
                    .dxInput(monospaced: true)
                    .disabled(running)
                Button("刷新缓存") { Task { await refreshCatalog() } }
                    .font(.caption.weight(.medium))
                    .buttonStyle(DXOutlineButton(compact: true))
                    .disabled(running || refreshing)
            }

            Text(catalogHint.isEmpty
                 ? "默认从缓存的全部商品中取最新 ID（\(store.newestCatalogID > 0 ? String(store.newestCatalogID) : "尚未缓存，请先浏览 / 搜索商品")）"
                 : catalogHint)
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
                    Text("申请 ID 个数").font(.caption).foregroundStyle(AppTheme.textSecondary)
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
            Text("共扫描设定个数的活动 ID；价格低于下限或屏蔽命中的会自动跳过，不重复提交已申请过的商品。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
        }
        .dxCard()
    }

    private var keywordCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("关键词屏蔽")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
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
            Text("用逗号、空格或换行分隔；标题包含任一关键词即跳过，不区分大小写。当前 \(SLBatchAccountParser.splitKeywords(keywordsText).count) 个屏蔽词。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
        }
        .dxCard()
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("申请账号（\(selectedAccounts.count) 个已选）")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)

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
                .frame(minHeight: 90, maxHeight: 180)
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
                HStack {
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
                .frame(maxHeight: 150)
            }
        }
        .dxCard()
    }

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !formError.isEmpty {
                Text(formError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("error"))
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
                            Text("开始批量申请")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DXPrimaryButton())
                }
            }
            if running || summary.scanned > 0 {
                Text("扫描 \(summary.scanned) 个 · 可申请 \(summary.eligible) 个 · 成功 \(summary.succeeded) 次 · 失败 \(summary.failed) 次\(summary.cancelled ? " · 已停止" : "")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
        .dxCard()
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("批量申请日志（石榴运行日志）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Text("\(batchLogs.count) 条")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            }
            if batchLogs.isEmpty {
                Text("开始后这里会实时显示每个 ID 的检查与每个账号的提交结果，同时写入石榴共享日志。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
            } else {
                ForEach(batchLogs) { line in
                    Text("\(line.stamp) \(line.text)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AppTheme.logText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .dxCard()
    }

    // MARK: - 动作

    private func refreshCatalog() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let acc = appAccounts.first
        do {
            let t = try await SLAPI.fetchTrialList(session: acc?.session, pageIndex: 1, pageSize: 100)
            let z = try await SLAPI.fetchZeroList(session: acc?.session, userId: acc?.serverId ?? 0,
                                                   pageIndex: 1, pageSize: 100, states: nil)
            store.mergeCatalogIDs(t.items.map { $0.id } + z.items.map { $0.id })
            if startIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.catalogUpdatedAt > 0 {
                startIDText = String(store.newestCatalogID)
            }
            catalogHint = "已刷新缓存：\(store.catalogIDs.count) 件，最新 ID \(store.newestCatalogID) · \(SLConfig.clock(store.catalogUpdatedAt))"
        } catch {
            catalogHint = "刷新缓存失败：\(error.localizedDescription)"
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
        guard let startID = Int64(startIDText.trimmingCharacters(in: .whitespacesAndNewlines)), startID > 0 else {
            formError = "请填写有效的起始 ID（可点「刷新缓存」自动获取）"
            return
        }
        guard let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)), (1...2000).contains(count) else {
            formError = "申请 ID 个数需在 1～2000 之间"
            return
        }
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
        let config = SLBatchConfig(startID: startID,
                                   descending: descending,
                                   count: count,
                                   minPrice: price,
                                   keywords: SLBatchAccountParser.splitKeywords(keywordsText),
                                   accounts: accounts)
        running = true
        summary = SLBatchSummary()
        store.log("批量", "开始：ID \(startID) 起\(descending ? "递减" : "递增") \(count) 个，最低价 ¥\(Int(price))，屏蔽词 \(config.keywords.count) 个，账号 \(accounts.count) 个")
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

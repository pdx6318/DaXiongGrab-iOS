import SwiftUI

struct ProductListView: View {
    /// nil 表示从顶栏进入（可选账号）；非 nil 表示从某账号卡片进入（直接为该账号定时）
    let targetAccountID: UUID?
    let onScheduled: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = DXStore.shared
    @State private var items: [Product] = []
    @State private var page = 1
    @State private var total = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorText = ""
    @State private var chooserProduct: Product?
    @State private var toast = ""

    private var subtitle: String {
        if let id = targetAccountID, let acc = store.account(id) {
            return "为「\(store.displayName(acc))」选商品 · 开抢前 3 秒自动开始"
        }
        return "点商品即可定时 · 开抢前 3 秒自动开始"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                Spacer()
                Button("刷新") { Task { await load(reset: true) } }
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.brand)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(AppTheme.card)

            if let toast = toast, !toast.isEmpty {
                Text(toast)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AppTheme.brand)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 6)
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    if loading && items.isEmpty {
                        HStack { ProgressView(); Text("正在加载 0元购 即将开始商品…").font(.subheadline) }
                            .padding(.top, 40)
                    } else if let errorText = errorText, items.isEmpty {
                        VStack(spacing: 8) {
                            Text("加载失败：\(errorText)\n点击重试")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.textSecondary)
                                .multilineTextAlignment(.center)
                            Button("刷新") { Task { await load(reset: true) } }
                                .buttonStyle(DXOutlineButton())
                        }
                        .padding(.top, 40)
                    } else if items.isEmpty {
                        Text("暂无即将开始的 0元购 商品")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(.top, 40)
                    } else {
                        ForEach(items) { product in
                            ProductRow(product: product,
                                       nowServerMs: store.nowServerMs,
                                       scheduledText: scheduledText(for: product),
                                       onTap: { choose(product) })
                        }
                        if loadingMore {
                            ProgressView("加载中…").padding()
                        } else if items.count < total {
                            Button("上拉加载更多") { Task { await load(reset: false) } }
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                                .padding()
                        } else {
                            Text("没有更多了")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.textHint)
                                .padding()
                        }
                    }
                }
                .padding()
            }
            .refreshable { await load(reset: true) }
        }
        .background(AppTheme.bg)
        .navigationTitle("0元购 · 即将开始")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(reset: true) }
        .sheet(item: $chooserProduct) { product in
            AccountChooserSheet(product: product, accounts: store.accounts, store: store) { ids in
                for id in ids { DXScheduler.shared.schedule(accountID: id, product: product) }
                onScheduled()
                showToast("已为 \(ids.count) 个账号定时：\(DXConfig.formatProductStart(product.startAtMs)) 开抢（提前 3 秒）")
            }
        }
    }

    private func load(reset: Bool) async {
        if loading || loadingMore { return }
        if reset { loading = true; page = 1; errorText = "" } else { loadingMore = true }
        do {
            let result = try await DXAPI.fetchUpcoming(pageNo: reset ? 1 : page + 1, pageSize: 20)
            if let offset = result.offsetMs { DXClock.shared.forceUpdate(offset) }
            if reset {
                items = result.items
                page = 1
            } else {
                let existing = Set(items.map { $0.tId })
                items.append(contentsOf: result.items.filter { !existing.contains($0.tId) })
                page += 1
            }
            total = result.total
            Task { await fillStocks(reset: reset) }
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
        loadingMore = false
    }

    private func fillStocks(reset: Bool) async {
        let snapshot = Array(items.prefix(reset ? 12 : 8))
        for item in snapshot {
            var p = item
            if await DXAPI.fillStock(&p) {
                await MainActor.run {
                    if let idx = items.firstIndex(where: { $0.tId == p.tId }) {
                        items[idx] = p
                    }
                }
            }
        }
    }

    private func scheduledText(for product: Product) -> String? {
        let matched = store.jobs.filter { $0.productID == product.tId }
        if matched.isEmpty { return nil }
        if matched.count == 1 { return "已定时：\(matched[0].label)" }
        return "已定时 \(matched.count) 个"
    }

    private func choose(_ product: Product) {
        guard product.isRemain && product.remainCount != 0 else {
            showToast("该商品库存已抢完，无法定时")
            return
        }
        guard product.startAtMs > store.nowServerMs else {
            showToast("该商品已过开抢时间，请刷新列表选择其它商品")
            return
        }
        if let id = targetAccountID {
            guard store.account(id) != nil else { return }
            if !store.account(id)!.hasSession {
                showToast("该账号尚未登录，请先返回主界面点击「登录」")
                return
            }
            DXScheduler.shared.schedule(accountID: id, product: product)
            onScheduled()
            showToast("已定时：\(DXConfig.formatProductStart(product.startAtMs)) 开抢（提前 3 秒）")
            return
        }
        chooserProduct = product
    }

    private func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toast == text { toast = "" }
        }
    }
}

private struct ProductRow: View {
    let product: Product
    let nowServerMs: Int64
    let scheduledText: String?
    let onTap: () -> Void

    private var stockText: String {
        if !product.isRemain || product.remainCount == 0 { return "已抢完" }
        if product.remainCount >= 0 && product.taskCount >= 0 {
            return "库存 \(product.remainCount)/\(product.taskCount) 份"
        }
        if product.taskCount >= 0 { return "限量 \(product.taskCount) 份" }
        return "库存待更新"
    }

    private var startText: String {
        let left = product.startAtMs - nowServerMs
        let day = DXConfig.formatProductStart(product.startAtMs)
        if left <= 0 { return "\(day) 已开抢" }
        if left <= 60_000 { return "\(day) 开抢 · 即将开始" }
        return "\(day) 开抢 · 还有 \(DXConfig.countdown(left))"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RemoteImageView(url: product.imageURL)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(product.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(2)
                Text(stockText)
                    .font(.caption)
                    .foregroundStyle((!product.isRemain || product.remainCount == 0) ? AppTheme.state("error") : AppTheme.textSecondary)
                if product.price > 0 {
                    Text(String(format: "原价 ¥%.2f", product.price))
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textHint)
                }
                Text(startText)
                    .font(.caption)
                    .foregroundStyle(AppTheme.state("info"))
                if let scheduledText = scheduledText {
                    Text(scheduledText)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.brand)
                }
            }
            Spacer(minLength: 2)
            Button("定时") { onTap() }
                .buttonStyle(DXOutlineButton())
                .frame(width: 62)
        }
        .padding(12)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}

private struct AccountChooserSheet: View {
    let product: Product
    let accounts: [Account]
    let store: DXStore
    let onPick: ([UUID]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let logged = accounts.filter { $0.hasSession }
                if logged.count > 1 {
                    Button("全部已登录账号一起定时（\(logged.count) 个）") {
                        onPick(logged.map { $0.id })
                        dismiss()
                    }
                    .foregroundStyle(AppTheme.brand)
                }
                ForEach(accounts) { acc in
                    Button {
                        onPick([acc.id])
                        dismiss()
                    } label: {
                        HStack {
                            Text(store.displayName(acc))
                            Spacer()
                            Text(acc.state.isActive ? "任务中" : (acc.hasSession ? "已登录" : "未登录"))
                                .font(.caption)
                                .foregroundStyle(acc.state.isActive ? AppTheme.state("warn")
                                                 : (acc.hasSession ? AppTheme.state("success") : AppTheme.textHint))
                        }
                    }
                    .disabled(acc.state.isActive)
                }
            }
            .navigationTitle("选择要定时的账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

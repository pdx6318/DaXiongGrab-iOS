import SwiftUI

/// 抢购秒杀筛选分类：对齐 16惠选首页「抢购秒杀」页签（state 0=全部 5=进行中 4=即将上线 6=还有机会）
enum SLSeckillFilter: Int, CaseIterable, Identifiable {
    case all = 0
    case running = 5
    case upcoming = 4
    case chance = 6

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .running: return "进行中"
        case .upcoming: return "即将上线"
        case .chance: return "还有机会"
        }
    }

    var emptyText: String {
        switch self {
        case .all: return "暂无抢购秒杀商品"
        case .running: return "当前没有进行中的秒杀商品"
        case .upcoming: return "暂无即将上线的秒杀商品"
        case .chance: return "暂无「还有机会」的秒杀商品"
        }
    }
}

/// 石榴「抢购秒杀」列表（/api/Index/wxIndex activityType=1）：补贴价秒杀商品，
/// 支持 全部 / 进行中 / 即将上线 / 还有机会 筛选；点开详情后可立即抢购或预约定时（沿用 0 元抢购引擎）。
struct SLSeckillListView: View {
    @Bindable private var store = SLStore.shared

    @State private var filter: SLSeckillFilter = .all
    @State private var items: [SLZeroProduct] = []
    @State private var page = 1
    @State private var loading = false
    @State private var loadingMore = false
    @State private var exhausted = false
    @State private var errorText = ""
    @State private var refreshedClock = ""
    @State private var requestSeq = 0
    @State private var detailProduct: SLZeroProduct?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                filterBar
                headerLine

                if loading && items.isEmpty {
                    loadingCard
                } else if items.isEmpty && !errorText.isEmpty {
                    errorCard
                } else if items.isEmpty {
                    emptyCard
                } else {
                    ForEach(items) { p in
                        SLZeroRow(product: p, isSeckill: true) { detailProduct = p }
                    }
                    footer
                }
            }
            .padding()
        }
        .background(AppTheme.bg)
        .navigationTitle("抢购秒杀")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新") { Task { await loadList(reset: true) } }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.brand)
                    .disabled(loading)
            }
        }
        .refreshable { await loadList(reset: true) }
        .task(id: filter) {
            await loadList(reset: true)
        }
        .sheet(item: $detailProduct) { p in
            SLZeroDetailSheet(product: p, isSeckill: true)
        }
    }

    // MARK: - 筛选栏

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(SLSeckillFilter.allCases) { f in
                filterPill(f)
            }
        }
    }

    private func filterPill(_ f: SLSeckillFilter) -> some View {
        let active = filter == f
        return Button {
            guard filter != f else { return }
            filter = f
        } label: {
            Text(f.title)
                .font(.caption.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : AppTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(active ? AppTheme.brand : AppTheme.card)
                .clipShape(Capsule())
                .overlay {
                    if !active {
                        Capsule().stroke(AppTheme.inputStroke, lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var headerLine: some View {
        HStack(spacing: 6) {
            Text("共显示 \(items.count) 件\(exhausted ? "" : "（上拉加载更多）")")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            if !refreshedClock.isEmpty {
                Text("· 更新于 \(refreshedClock)")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textHint)
            }
            Spacer(minLength: 2)
            Text("补贴价秒杀")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
        }
    }

    private var loadingCard: some View {
        HStack(spacing: 8) {
            ProgressView().tint(AppTheme.brand)
            Text("正在加载抢购秒杀商品…")
                .font(.subheadline)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .dxCard()
    }

    private var errorCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AppTheme.state("warn"))
            Text("加载失败：\(errorText)")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button("重试") { Task { await loadList(reset: true) } }
                .buttonStyle(DXOutlineButton(compact: true))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .dxCard()
    }

    private var emptyCard: some View {
        Text(filter.emptyText)
            .font(.subheadline)
            .foregroundStyle(AppTheme.textHint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
            .dxCard()
    }

    @ViewBuilder
    private var footer: some View {
        if !exhausted {
            HStack {
                Spacer()
                if loadingMore {
                    ProgressView().tint(AppTheme.brand)
                } else {
                    Text("上拉加载更多")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textHint)
                }
                Spacer()
            }
            .padding(.vertical, 10)
            .onAppear {
                Task { await loadList(reset: false) }
            }
        } else {
            Text("已加载全部 \(items.count) 件")
                .font(.caption)
                .foregroundStyle(AppTheme.textHint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
    }

    // MARK: - 加载

    @MainActor
    private func loadList(reset: Bool) async {
        if reset {
            requestSeq += 1
            let seq = requestSeq
            let targetFilter = filter
            loading = true
            loadingMore = false
            errorText = ""
            exhausted = false
            defer {
                if seq == requestSeq { loading = false }
            }
            do {
                let res = try await SLAPI.fetchSeckillList(state: targetFilter.rawValue,
                                                            pageIndex: 1,
                                                            pageSize: SLConfig.seckillPageSize)
                guard seq == requestSeq, targetFilter == filter else { return }
                items = res
                page = 1
                exhausted = res.count < SLConfig.seckillPageSize
                refreshedClock = SLConfig.clock(DXClock.nowServerMs())
            } catch {
                guard seq == requestSeq, targetFilter == filter else { return }
                items = []
                errorText = error.localizedDescription
            }
        } else {
            guard !loading, !loadingMore, !exhausted else { return }
            let seq = requestSeq
            let targetFilter = filter
            let targetPage = page + 1
            loadingMore = true
            defer {
                if seq == requestSeq { loadingMore = false }
            }
            do {
                let res = try await SLAPI.fetchSeckillList(state: targetFilter.rawValue,
                                                            pageIndex: targetPage,
                                                            pageSize: SLConfig.seckillPageSize)
                guard seq == requestSeq, targetFilter == filter else { return }
                let existing = Set(items.map { $0.id })
                let fresh = res.filter { !existing.contains($0.id) }
                items.append(contentsOf: fresh)
                page = targetPage
                exhausted = res.count < SLConfig.seckillPageSize || fresh.isEmpty
            } catch {
                // 加载更多失败时保留已有列表，下次上拉重试
            }
        }
    }
}

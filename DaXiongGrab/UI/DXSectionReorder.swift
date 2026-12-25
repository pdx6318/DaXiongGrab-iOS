import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 可折叠栏目长按排序：顺序按页面持久化到共享偏好。
enum DXSectionOrder {
    static func load(page: String, all: [String]) -> [String] {
        let saved = (DXShared.defaults.array(forKey: key(page)) as? [String]) ?? []
        var out = saved.filter { all.contains($0) }
        for id in all where !out.contains(id) { out.append(id) }
        return out
    }

    static func save(page: String, order: [String]) {
        DXShared.defaults.set(order, forKey: key(page))
    }

    private static func key(_ page: String) -> String { "dx_section_order_\(page)" }
}

@Observable
final class DXSortContext {
    let page: String
    let allIDs: [String]
    var order: [String]
    var sorting = false
    var overID: String?

    init(page: String, allIDs: [String]) {
        self.page = page
        self.allIDs = allIDs
        self.order = DXSectionOrder.load(page: page, all: allIDs)
    }

    @MainActor func enterSort() {
        guard !sorting else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeInOut(duration: 0.2)) { sorting = true }
    }

    @MainActor func move(from: String, to: String) {
        guard from != to,
              let fromIdx = order.firstIndex(of: from),
              let toIdx = order.firstIndex(of: to) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            let item = order.remove(at: fromIdx)
            order.insert(item, at: toIdx)
        }
        DXSectionOrder.save(page: page, order: order)
    }
}

private struct DXSortContextKey: EnvironmentKey {
    static let defaultValue: DXSortContext? = nil
}

extension EnvironmentValues {
    var dxSortContext: DXSortContext? {
        get { self[DXSortContextKey.self] }
        set { self[DXSortContextKey.self] = newValue }
    }
}

private struct DXSortableHeaderModifier: ViewModifier {
    @Environment(\.dxSortContext) private var ctx

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45)
                .onEnded { _ in ctx?.enterSort() }
        )
    }
}

extension View {
    /// 加在可折叠栏目的标题行上：长按 0.45 秒进入排序模式
    func dxSortableHeader() -> some View {
        modifier(DXSortableHeaderModifier())
    }
}

private struct DXSectionDropDelegate: DropDelegate {
    let target: String
    let ctx: DXSortContext

    func dropEntered(info: DropInfo) { Task { @MainActor in ctx.overID = target } }
    func dropExited(info: DropInfo) { Task { @MainActor in if ctx.overID == target { ctx.overID = nil } } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        Task { @MainActor in ctx.overID = nil }
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let from = object as? String else { return }
            Task { @MainActor in ctx.move(from: from, to: target) }
        }
        return true
    }
}

/// 按保存顺序渲染页面内的可折叠栏目；排序模式下显示 ⋮⋮ 拖拽把手与目标高亮。
struct DXReorderableStack<Content: View>: View {
    let page: String
    let allIDs: [String]
    let available: [String]
    @ViewBuilder let content: (String) -> Content
    @State private var ctx: DXSortContext

    init(page: String, allIDs: [String], available: [String]? = nil,
         @ViewBuilder content: @escaping (String) -> Content) {
        self.page = page
        self.allIDs = allIDs
        self.available = available ?? allIDs
        self.content = content
        _ctx = State(wrappedValue: DXSortContext(page: page, allIDs: allIDs))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if ctx.sorting {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.brand)
                    Text("排序模式：拖动 ⋮⋮ 调整栏目顺序")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer(minLength: 4)
                    Button("完成") {
                        withAnimation(.easeInOut(duration: 0.2)) { ctx.sorting = false }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.brand)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AppTheme.logBG)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            ForEach(ctx.order.filter { available.contains($0) }, id: \.self) { key in
                HStack(alignment: .top, spacing: 2) {
                    if ctx.sorting {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(AppTheme.brand)
                            .frame(width: 18, height: 30)
                            .contentShape(Rectangle())
                            .onDrag { NSItemProvider(object: key as NSString) }
                    }
                    content(key)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onDrop(of: [.text], delegate: DXSectionDropDelegate(target: key, ctx: ctx))
                .overlay {
                    if ctx.sorting && ctx.overID == key {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(AppTheme.brand, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .environment(\.dxSortContext, ctx)
    }
}

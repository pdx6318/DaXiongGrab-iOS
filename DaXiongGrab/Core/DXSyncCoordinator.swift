import Foundation

/// 主 App 侧的共享状态同步循环：
/// 隧道扩展执行定时任务后会更新共享状态文件（账号状态、定时、剩余任务、日志），
/// 这里每秒检查一次并在有变化时刷新调度器 / 关键词提醒的本地状态。
@MainActor
final class DXSyncCoordinator {
    static let shared = DXSyncCoordinator()

    private var task: Task<Void, Never>?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.tick()
            }
        }
    }

    func tick() {
        let dxChanged = DXStore.shared.reloadStateIfChanged()
        let slChanged = SLStore.shared.reloadStateIfChanged()
        if dxChanged || slChanged {
            DXScheduler.shared.reconcileWithStore()
            SLScheduler.shared.reconcileWithStore()
            DXKeywordAlerts.shared.reconcileWithStore()
        }
    }
}

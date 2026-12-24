import Foundation
import BackgroundTasks
import UIKit

/// 后台刷新兜底：音频保活万一被系统打断 / 挂起时，尽量在下一个定时任务临近前被系统唤醒，
/// 唤醒后立即重新拉起保活音频；进程恢复执行后，既有的定时等待任务会继续按准点发起抢购。
@MainActor
final class DXBackgroundRefresh {
    static let shared = DXBackgroundRefresh()
    static let identifier = "com.qianggou.zhushou.ios.refresh"

    private var lastSubmittedEarliest: TimeInterval = 0
    private var lastSubmitAt: TimeInterval = 0

    /// 必须在 didFinishLaunching 中注册
    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in self.handle(refresh) }
        }
    }

    private func handle(_ task: BGAppRefreshTask) {
        let gate = BGCompletionGate(task: task)
        let work = Task { @MainActor in
            DXStore.shared.logSystem("保活", "系统后台刷新唤醒：重新确认保活并检查任务")
            DXScheduler.shared.ensureKeepAliveRunning()
            DXKeepAlive.shared.reassertAfterBackground()
            await DXKeywordAlerts.shared.checkIfDue()
            await SLScheduler.shared.checkIfDue()
            DXStore.shared.save()
            // 后台刷新约有 30 秒预算：若当前有等待中的定时任务，尽量撑到临近到点执行
            if !DXScheduler.shared.waitingAccountIDs.isEmpty {
                try? await Task.sleep(nanoseconds: 24_000_000_000)
            }
            gate.finish(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
            gate.finish(success: false)
        }
        scheduleIfNeeded(force: true)
    }

    /// 按「最近一个定时任务（提前 90 秒）/ 关键词下一次检测」提交后台刷新申请
    func scheduleIfNeeded(force: Bool = false) {
        let store = DXStore.shared
        let now = DXClock.shared.nowServerMs()
        var earliest: Int64?
        for job in store.jobs {
            let t = job.targetServerAt - 90_000
            if t > now { earliest = min(earliest ?? t, t) }
        }
        let alert = store.alertSettings
        if alert.enabled, !alert.cleanedKeywords.isEmpty {
            let next = DXKeywordAlerts.nextSlot(after: now, settings: alert)
            if next > now { earliest = min(earliest ?? next, next) }
        }
        let nowSec = Date().timeIntervalSince1970
        guard let target = earliest, target > now else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            lastSubmittedEarliest = 0
            return
        }
        let delaySec = Double(target - now) / 1000.0
        let fireDate = Date().addingTimeInterval(max(30, delaySec))
        if !force, abs(fireDate.timeIntervalSince1970 - lastSubmittedEarliest) < 30,
           nowSec - lastSubmitAt < 180 {
            return
        }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        let req = BGAppRefreshTaskRequest(identifier: Self.identifier)
        req.earliestBeginDate = fireDate
        do {
            try BGTaskScheduler.shared.submit(req)
            lastSubmittedEarliest = fireDate.timeIntervalSince1970
            lastSubmitAt = nowSec
        } catch {
            if nowSec - lastSubmitAt >= 60 {
                DXStore.shared.logSystem("保活", "后台刷新申请提交失败：\(error.localizedDescription)")
                DXStore.shared.save()
                lastSubmitAt = nowSec
            }
        }
    }
}

/// 保证 BGTask.setTaskCompleted 只被调用一次（任务到期回调与正常完成可能并发）
private final class BGCompletionGate {
    private let lock = NSLock()
    private var done = false
    private let task: BGTask

    init(task: BGTask) {
        self.task = task
    }

    func finish(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        task.setTaskCompleted(success: success)
    }
}

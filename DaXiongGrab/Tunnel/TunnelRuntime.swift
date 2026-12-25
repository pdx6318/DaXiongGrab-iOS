import Foundation
import NetworkExtension

/// 隧道扩展进程内的定时任务引擎：
/// 复用主 App 的全部调度核心（DXScheduler / SLScheduler / DXKeywordAlerts / DXStore / SLStore），
/// 通过 App Group 共享状态与共享日志与主 App 协同；主 App 被上划关闭后仍持续运行。
@MainActor
final class TunnelRuntime {
    static let shared = TunnelRuntime()

    private var loopTask: Task<Void, Never>?
    private var started = false
    private var lastLicenseActive = true
    private var lastHeartbeatAt: Int64 = 0

    func start() {
        guard !started else { return }
        started = true
        DXShared.migrateIfNeeded()
        let stamp = DXClock.shared.stamp()
        SharedLog.shared.append(.system, account: "隧道", text: "VPN 隧道扩展启动（App Group 共享容器：\(DXShared.isAppGroupAvailable ? "可用" : "不可用")）", stamp: stamp)
        if !DXShared.isAppGroupAvailable {
            SharedLog.shared.append(.system, account: "隧道", text: "⚠ 未获取 App Group 共享容器：隧道进程无法读取主 App 的账号与定时任务（需要签名包含 App Group 权限）", stamp: stamp)
        }
        // 触发 Store 初始化（读取共享状态）并启动调度核心
        _ = DXStore.shared
        _ = SLStore.shared
        _ = LicenseManager.shared.refreshLocalStatus()
        DXScheduler.shared.bootstrap()
        SLScheduler.shared.bootstrap()
        DXKeywordAlerts.shared.bootstrap()
        lastLicenseActive = LicenseManager.shared.status.isActive
        startLoop()
    }

    func stop(reason: NEProviderStopReason) {
        loopTask?.cancel()
        loopTask = nil
        started = false
        SharedLog.shared.append(.system, account: "隧道", text: "VPN 隧道扩展停止（reason=\(reason.rawValue)），定时任务保留在共享状态中", stamp: DXClock.shared.stamp())
    }

    private func startLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.tick()
            }
        }
    }

    /// 供主 App 消息触发立即对齐
    func reconcileNow() {
        tick()
    }

    private func tick() {
        // 同步主 App 修改过的共享状态（账号 / 定时 / 设置 / 额度）
        DXStore.shared.reloadStateIfChanged()
        SLStore.shared.reloadStateIfChanged()

        // 授权校验：到期 / 被停用 / 作废立即停止全部任务
        let status = LicenseManager.shared.refreshLocalStatus()
        let active = status.isActive
        if active != lastLicenseActive {
            lastLicenseActive = active
            SharedLog.shared.append(.system, account: "隧道",
                                    text: active ? "授权校验通过，隧道继续执行定时任务" : "⚠ 授权失效（\(status.message)），隧道停止全部定时与抢购任务",
                                    stamp: DXClock.shared.stamp())
        }
        if active {
            DXScheduler.shared.reconcileWithStore()
            SLScheduler.shared.reconcileWithStore()
            DXKeywordAlerts.shared.reconcileWithStore()
        } else {
            DXScheduler.shared.cancelAllForLicenseLock()
            SLScheduler.shared.cancelAllForLicenseLock()
        }

        // 每 10 分钟写一条心跳日志，便于确认扩展仍在后台运行
        let now = DXClock.nowServerMs()
        if lastHeartbeatAt == 0 || now - lastHeartbeatAt >= 10 * 60_000 {
            lastHeartbeatAt = now
            let waiting = DXStore.shared.jobs.count
            let slWaiting = SLStore.shared.grabTasks.count + SLStore.shared.trialJobs.count
            SharedLog.shared.append(.system, account: "隧道",
                                    text: "💓 隧道心跳：后台常驻运行中（大熊定时 \(waiting) 个 · 石榴定时 \(slWaiting) 个）",
                                    stamp: DXClock.shared.stamp())
        }
    }
}

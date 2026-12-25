import Foundation
import NetworkExtension

/// 独立 GCD 串行队列定时器（参考工程实测方案）：
/// 扩展进程没有 UIApplication，DispatchQueue.main / Timer 依赖主 RunLoop 可能永不触发；
/// 这里用独立串行队列 + DispatchWorkItem.asyncAfter 驱动，完全不依赖 RunLoop。
final class TunnelTicker {
    static let shared = TunnelTicker()

    private let queue = DispatchQueue(label: "com.qianggou.zhushou.ios.tunnel.ticker", qos: .utility)
    private var work: DispatchWorkItem?
    private var fire: (() -> Void)?
    private var running = false

    private init() {}

    func start(_ fire: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.fire = fire
            guard !self.running else { return }
            self.running = true
            self.scheduleNext(after: 0.5)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.running = false
            self.work?.cancel()
            self.work = nil
            self.fire = nil
        }
    }

    /// 仅在 queue 上调用
    private func scheduleNext(after delay: TimeInterval) {
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.fire?()
            guard self.running else { return }
            self.scheduleNext(after: 1.0)
        }
        work = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

/// 隧道扩展进程内的定时任务引擎：
/// 复用主 App 的全部调度核心（DXScheduler / SLScheduler / DXKeywordAlerts / DXStore / SLStore），
/// 通过 App Group 共享状态与共享日志与主 App 协同；主 App 被上划关闭后仍持续运行。
/// 运行在扩展专用的 DXEngineActor（不依赖主队列 RunLoop），每秒由 TunnelTicker 唤醒一次。
@DXEngineActor
final class TunnelRuntime {
    static let shared = TunnelRuntime()

    private var started = false
    private var lastLicenseActive = true
    private var lastHeartbeatAt: Int64 = 0

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        DXShared.migrateIfNeeded()
        let stamp = DXClock.shared.stamp()
        SharedLog.shared.append(.system, account: "隧道",
                                text: "VPN 隧道扩展启动 | PID \(getpid()) | 容器 \(DXShared.activeGroupID ?? "本沙盒回退") | \(DXShared.logChannelDescription)",
                                stamp: stamp)
        SharedLog.shared.append(.system, account: "隧道",
                                text: DXShared.signingDiagnostics(),
                                stamp: DXClock.shared.stamp())
        if !DXShared.isAppGroupAvailable {
            SharedLog.shared.append(.system, account: "隧道",
                                    text: "⚠ 未获取 App Group 共享容器：隧道进程无法读取主 App 的账号与定时任务（需全能签重签时同时授予主 App 与扩展 App Groups）｜探测：\(DXShared.groupProbeDiagnostics())",
                                    stamp: DXClock.shared.stamp())
        }
        // 触发 Store 初始化（读取共享状态）并启动调度核心
        _ = DXStore.shared
        _ = SLStore.shared
        LicenseManager.shared.start()
        DXScheduler.shared.bootstrap()
        SLScheduler.shared.bootstrap()
        DXKeywordAlerts.shared.bootstrap()
        lastLicenseActive = LicenseManager.shared.status.isActive
        // 独立 GCD 串行队列每秒唤醒（不依赖主 RunLoop）
        TunnelTicker.shared.start {
            Task { @DXEngineActor in
                TunnelRuntime.shared.tick()
            }
        }
        SharedLog.shared.append(.system, account: "隧道",
                                text: "定时引擎已接管：大熊定时 \(DXStore.shared.jobs.count) 个 · 石榴预约 \(SLStore.shared.grabTasks.count) 个 · 试用 \(SLStore.shared.trialJobs.count) 个 · 授权 \(lastLicenseActive ? "有效" : "失效")",
                                stamp: DXClock.shared.stamp())
    }

    func stop(reason: NEProviderStopReason) {
        TunnelTicker.shared.stop()
        started = false
        SharedLog.shared.append(.system, account: "隧道",
                                text: "VPN 隧道扩展停止（reason=\(reason.rawValue)），定时任务保留在共享状态中",
                                stamp: DXClock.shared.stamp())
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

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
                                text: "VPN 通道已启动，后台定时服务就绪",
                                stamp: stamp)
        if !DXShared.isAppGroupAvailable {
            SharedLog.shared.append(.system, account: "隧道",
                                    text: "⚠ 无法读取共享数据，请重新签名安装后再开启 VPN 通道",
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
                                text: "后台定时已接管：大熊定时 \(DXStore.shared.jobs.count) 个 · 石榴定时 \(SLStore.shared.grabTasks.count + SLStore.shared.trialJobs.count) 个",
                                stamp: DXClock.shared.stamp())
    }

    func stop(_ reason: NEProviderStopReason, markExternalClose: Bool = false) {
        TunnelTicker.shared.stop()
        started = false
        if markExternalClose {
            // 记录「VPN 被外部原因关闭」：用户若没点通知而是稍后手动打开 App，首页会提示已切换为音频保活
            DXStore.shared.vpnExternalClosePending = true
            DXStore.shared.vpnTunnelEnabled = false
            DXStore.shared.save()
        }
        SharedLog.shared.append(.system, account: "隧道",
                                text: "VPN 通道已停止，定时任务已保存",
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
                                    text: active ? "授权正常，后台定时继续执行" : "⚠ 授权已失效，后台定时任务已停止，请续期后重试",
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
                                    text: "💓 后台常驻运行中（大熊定时 \(waiting) 个 · 石榴定时 \(slWaiting) 个）",
                                    stamp: DXClock.shared.stamp())
        }
    }
}

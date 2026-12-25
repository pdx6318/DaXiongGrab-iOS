import UIKit
import UserNotifications

final class AppDelegate: UIResponder, UIApplicationDelegate {
    // UNUserNotificationCenter.delegate 是 weak，必须强引用，否则前台通知不会展示
    private let notificationDelegate = DXNotificationDelegate()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        // 注册后台刷新兜底（需在启动完成前注册）
        MainActor.assumeIsolated {
            DXShared.migrateIfNeeded()
            DXStore.shared.logSystem("共享", "日志与状态容器：\(DXShared.logChannelDescription)")
            DXStore.shared.logSystem("共享", DXShared.signingDiagnostics())
            DXStore.shared.logSystem("共享", "App Group 探测：\(DXShared.groupProbeDiagnostics())")
            DXBackgroundRefresh.shared.register()
            SharedLogHub.shared.start()
            DXSyncCoordinator.shared.start()
            _ = DXVPNTunnelManager.shared
        }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // 多争取一段后台执行时间；低振幅白噪音保活开启时由音频会话持续保持进程存活
        Task { @MainActor in
            DXScheduler.shared.ensureKeepAliveRunning()
            DXKeepAlive.shared.reassertAfterBackground()
            DXStore.shared.logSystem("保活", "进入后台 · 保活状态 [\(DXKeepAlive.shared.channelSummary)]（活动任务 \(DXStore.shared.jobs.count) 个）")
            DXStore.shared.save()
            DXBackgroundRefresh.shared.scheduleIfNeeded(force: true)
        }
        guard backgroundTask == .invalid else { return }
        backgroundTask = application.beginBackgroundTask(withName: "dx_keepalive") { [weak self] in
            guard let self = self else { return }
            application.endBackgroundTask(self.backgroundTask)
            self.backgroundTask = .invalid
        }
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Task { @MainActor in
            DXStore.shared.pruneExpiredGrabLimits()
            DXScheduler.shared.ensureKeepAliveRunning()
            DXStore.shared.logSystem("保活", "回到前台 · 保活状态 [\(DXKeepAlive.shared.channelSummary)]")
            DXStore.shared.save()
            await DXKeywordAlerts.shared.checkIfDue()
            await SLScheduler.shared.checkIfDue()
            DXKeywordAlerts.shared.restart()
            await DXVPNTunnelManager.shared.syncFromPreferences()
            SharedLogHub.shared.reloadAll()
            DXSyncCoordinator.shared.tick()
        }
        guard backgroundTask != .invalid else { return }
        application.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func application(_ application: UIApplication,
                     performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            DXScheduler.shared.bootstrap()
            DXScheduler.shared.ensureKeepAliveRunning()
            DXKeepAlive.shared.reassertAfterBackground()
            DXStore.shared.pruneExpiredGrabLimits()
            DXStore.shared.reloadStateIfChanged()
            SLStore.shared.reloadStateIfChanged()
            await DXKeywordAlerts.shared.checkIfDue()
            await SLScheduler.shared.checkIfDue()
            DXScheduler.shared.reconcileWithStore()
            SLScheduler.shared.reconcileWithStore()
            DXStore.shared.save()
            SLStore.shared.save()
            completionHandler(.newData)
        }
    }
}

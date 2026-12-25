@preconcurrency import Foundation
@preconcurrency import UserNotifications

/// 统一的本地通知出口（主 App 与 VPN 隧道扩展共用）。
///
/// 关键修正：
/// 1) 扩展进程里 `UNUserNotificationCenter.current().getNotificationSettings()` 读的是扩展 Bundle，
///    经常返回 `.notDetermined`，且 `trigger: nil` 的即时通知会被系统静默丢弃；
///    因此扩展侧一律不做授权预检，统一使用短延时 `UNTimeIntervalNotificationTrigger` 投递。
/// 2) 所有通知先经 App Group 共享文件锁 `DXNotifyDedupe` 认领，双进程重复触发只弹一条。
/// 3) 每条通知使用稳定的 identifier，避免图片补发 / 状态刷新产生重复横幅。
enum DXLocalNotifier {
    @discardableResult
    static func post(
        title: String,
        body: String,
        identifier: String,
        dedupeKey: String,
        dedupeWindow: TimeInterval = 120,
        userInfo: [String: Any] = [:],
        threadIdentifier: String? = nil,
        timeSensitive: Bool = true,
        attachmentFile: URL? = nil,
        delay: TimeInterval = 0
    ) -> Bool {
        guard !title.isEmpty else { return false }
        guard DXNotifyDedupe.claim(key: dedupeKey, window: dedupeWindow) else { return false }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = userInfo
        if let threadIdentifier = threadIdentifier { content.threadIdentifier = threadIdentifier }
        if timeSensitive { content.interruptionLevel = .timeSensitive }

        var tmpIcon: URL?
        if let attachmentFile = attachmentFile {
            if let att = try? UNNotificationAttachment(identifier: "dx-img", url: attachmentFile, options: nil) {
                content.attachments = [att]
            }
        } else if let (att, tmp) = bundledIconAttachment() {
            content.attachments = [att]
            tmpIcon = tmp
        }

        // 扩展里必须用时间触发器（短延时）：trigger=nil 在 Network Extension 进程中会被丢弃
        #if TUNNEL_EXTENSION
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(0.35, delay), repeats: false)
        #else
        let trigger: UNNotificationTrigger? = delay > 0
            ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            : nil
        #endif

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { _ in
            if let tmpIcon = tmpIcon { try? FileManager.default.removeItem(at: tmpIcon) }
        }
        return true
    }

    /// VPN 通道被关闭的统一提醒（主 App 与隧道扩展共用去重键，只弹一条）
    static func postVPNDisabled() {
        _ = post(
            title: "VPN 通道已关闭",
            body: "后台定时任务已停止，点此直达后台保活开关重新开启 VPN 通道，或改用音频 / 定位保活，避免错过开抢。",
            identifier: "dx_vpn_disabled",
            dedupeKey: "vpn-disabled",
            dedupeWindow: 180,
            userInfo: ["module": "dx", "kind": "vpn_disabled"],
            threadIdentifier: "dx-system",
            timeSensitive: true,
            delay: 1.0
        )
    }

    private static func bundledIconAttachment() -> (UNNotificationAttachment, URL)? {
        guard let src = Bundle.main.url(forResource: "dx_notify_icon", withExtension: "png") else { return nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dx_notify_icon_\(UUID().uuidString).png")
        do {
            try FileManager.default.copyItem(at: src, to: tmp)
            let att = try UNNotificationAttachment(identifier: "dx-icon", url: tmp, options: nil)
            return (att, tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
    }
}

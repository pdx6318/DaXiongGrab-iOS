@preconcurrency import Foundation
import UIKit
@preconcurrency import UserNotifications

extension Notification.Name {
    /// 点击石榴通知 → 切到「石榴抢购」标签
    static let slSelectTab = Notification.Name("slSelectTab")
    /// 石榴页面消费待打开的 H5 目标
    static let slOpenTarget = Notification.Name("slOpenTarget")
}

/// 通知点击后要打开的目标（由 RootTabView / SLHomeView 消费）
struct SLNotificationTarget {
    let accountID: UUID?
    let orderId: String
    let kind: String
}

#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
final class SLPendingRouter {
    static let shared = SLPendingRouter()
    private var pending: SLNotificationTarget?

    func receive(_ target: SLNotificationTarget) {
        pending = target
        NotificationCenter.default.post(name: .slOpenTarget, object: nil)
    }

    func consume() -> SLNotificationTarget? {
        let t = pending
        pending = nil
        return t
    }
}

/// 石榴模块本地通知：0元抢购成功（立即文字 + 补商品大图）、待提交订单带图提醒、定时申请结果。
/// 所有通知都附带打包的 `dx_notify_icon.png`（已替换为新图标）。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
final class SLNotifications {
    static let shared = SLNotifications()
    private let center = UNUserNotificationCenter.current()

    // MARK: - 0元抢购预约兜底提醒

    func scheduleGrabBackup(for task: SLGrabTask, names: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(task.displayTitle) · 石榴0元抢购即将开始"
        content.body = "整点后 \(task.offsetSec) 秒发起抢购，正在准备自动抢购（\(names)）"
        content.sound = .default
        content.userInfo = ["module": "sl", "kind": "sl_grab_backup", "activityId": NSNumber(value: task.activityId)]
        let fireDate = DXClock.shared.localDate(fromServerMs: task.targetAt)
        let interval = fireDate.timeIntervalSinceNow
        guard interval > 1 else { return }
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let req = UNNotificationRequest(identifier: backupID(task.activityId), content: content, trigger: trigger)
        center.add(req) { _ in
            if let tmp = tmpIcon { try? FileManager.default.removeItem(at: tmp) }
        }
    }

    func cancelGrabBackup(activityId: Int64) {
        center.removePendingNotificationRequests(withIdentifiers: [backupID(activityId)])
    }

    // MARK: - 0元抢购成功

    func notifyGrabSuccess(accountLocalID: UUID, accountName: String, platform: String,
                           productTitle: String, imgUrl: String, orderId: String, timeoutSec: Int) {
        let ts = timeoutSec > 0 ? timeoutSec : SLConfig.defaultOrderTimeOutSec
        let timeoutMin = max(1, Int(ceil(Double(ts) / 60.0)))
        let pf = platform.trimmingCharacters(in: .whitespaces).isEmpty ? "订单" : platform.trimmingCharacters(in: .whitespaces)
        let title = "0元抢购成功 · \(productTitle)（\(pf)）"
        let body = "立即点开下单并提交！订单号 \(orderId.isEmpty ? "-" : orderId)（账号 \(accountName)，提交时限约 \(timeoutMin) 分钟，以订单页倒计时为准，超时自动关闭）"
        let info: [String: Any] = [
            "module": "sl", "kind": "sl_grab_success",
            "accountID": accountLocalID.uuidString, "orderId": orderId
        ]
        let identifier = "sl-grab-\(UUID().uuidString)"

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = info
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "sl-grab"
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { [weak self] error in
            if let tmp = tmpIcon { try? FileManager.default.removeItem(at: tmp) }
            if error != nil {
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in
                    self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
                }
                #else
                Task { @MainActor in
                    self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
                }
                #endif
            }
        }
        // 异步补商品大图（只更新内容，不阻塞立即提醒）
        if !imgUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attachImageAndUpdate(identifier: identifier, title: title, body: body, imgUrl: imgUrl,
                                 userInfo: info, timeSensitive: true)
        }
    }

    // MARK: - 待提交订单提醒

    func notifyPendingOrder(accountLocalID: UUID, accountName: String, order: SLPendingOrder) {
        let pfRaw = order.platform.trimmingCharacters(in: .whitespacesAndNewlines)
        let pf = pfRaw.isEmpty ? "订单" : pfRaw
        let title = "【\(pf)】申请到了：\(order.displayTitle)"
        let mins = order.remainingMinutes
        let body = mins > 0
            ? "账号 \(accountName) · 剩余约 \(mins) 分钟提交（以订单页倒计时为准），超时自动关闭"
            : "账号 \(accountName) · 待提交，请尽快去下单"
        let info: [String: Any] = [
            "module": "sl", "kind": "sl_pending",
            "accountID": accountLocalID.uuidString, "orderId": String(order.id)
        ]
        let identifier = "sl-pending-\(order.id)-\(UUID().uuidString.prefix(4))"
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = info
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "sl-pending"
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { [weak self] error in
            if let tmp = tmpIcon { try? FileManager.default.removeItem(at: tmp) }
            if error != nil {
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in
                    self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
                }
                #else
                Task { @MainActor in
                    self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
                }
                #endif
            }
        }
        if !order.img.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attachImageAndUpdate(identifier: identifier, title: title, body: body, imgUrl: order.img,
                                 userInfo: info, timeSensitive: true)
        }
    }

    // MARK: - 定时申请结果 / 普通文本

    func notifyTrialResult(_ text: String) {
        notifyText(title: "定时申请完成", body: text, kind: "sl_trial_result")
    }

    func notifyText(title: String, body: String, kind: String = "sl_text") {
        guard !body.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["module": "sl", "kind": kind]
        content.interruptionLevel = .timeSensitive
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        let identifier = "sl-text-\(UUID().uuidString)"
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { _ in
            if let tmp = tmpIcon { try? FileManager.default.removeItem(at: tmp) }
        }
    }

    // MARK: - 附件

    private func makeBundledIconAttachment() -> (UNNotificationAttachment, URL)? {
        guard let src = Bundle.main.url(forResource: "dx_notify_icon", withExtension: "png") else { return nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sl_notify_icon_\(UUID().uuidString).png")
        do {
            try FileManager.default.copyItem(at: src, to: tmp)
            let attachment = try UNNotificationAttachment(identifier: "sl-icon", url: tmp, options: nil)
            return (attachment, tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
    }

    private func attachImageAndUpdate(identifier: String, title: String, body: String, imgUrl: String,
                                      userInfo: [String: Any], timeSensitive: Bool) {
        guard let url = SLConfig.imageURL(imgUrl) else { return }
        var req = URLRequest(url: url)
        req.setValue(SLConfig.referer, forHTTPHeaderField: "Referer")
        req.setValue(SLConfig.origin, forHTTPHeaderField: "Origin")
        req.setValue(SLConfig.userAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data, let image = UIImage(data: data),
                  let jpg = image.jpegData(compressionQuality: 0.85) else { return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sl_notify_\(UUID().uuidString).jpg")
            try? jpg.write(to: tmp)
            guard let attachment = try? UNNotificationAttachment(identifier: "img", url: tmp, options: nil) else {
                try? FileManager.default.removeItem(at: tmp)
                return
            }
            let updated = UNMutableNotificationContent()
            updated.title = title
            updated.body = body
            updated.sound = .default
            updated.userInfo = userInfo
            updated.interruptionLevel = timeSensitive ? .timeSensitive : .active
            updated.attachments = [attachment]
            let request = UNNotificationRequest(identifier: identifier, content: updated, trigger: nil)
            UNUserNotificationCenter.current().add(request) { _ in
                try? FileManager.default.removeItem(at: tmp)
            }
        }.resume()
    }

    private func backupID(_ activityId: Int64) -> String { "sl-grab-backup-\(activityId)" }
}

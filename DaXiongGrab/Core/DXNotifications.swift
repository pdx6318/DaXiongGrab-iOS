import Foundation
import UserNotifications

extension Notification.Name {
    static let dxOpenTaskCenter = Notification.Name("dxOpenTaskCenter")
}

/// 本地通知：定时兜底提醒（即使进程被系统杀掉也能到点提醒）+ 抢购结果通知。
@MainActor
final class DXNotifications {
    static let shared = DXNotifications()
    private let center = UNUserNotificationCenter.current()
    private(set) var authorized = false

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in self.authorized = granted }
        }
    }

    func scheduleBackup(for job: ScheduledJob, accountName: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(accountName) · 大熊抢购即将开始"
        content.body = "\(job.productTitle.isEmpty ? "商品 " + job.productID : job.productTitle) 即将开抢，正在准备自动抢购"
        content.sound = .default
        content.userInfo = ["accountID": job.accountID.uuidString, "kind": "backup"]

        let fireDate = DXClock.shared.localDate(fromServerMs: job.targetServerAt)
        let interval = fireDate.timeIntervalSinceNow
        guard interval > 1 else { return }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let req = UNNotificationRequest(identifier: backupID(job.accountID), content: content, trigger: trigger)
        center.add(req) { _ in }
    }

    func cancelBackup(accountID: UUID) {
        center.removePendingNotificationRequests(withIdentifiers: [backupID(accountID)])
    }

    func cancelAllBackups() {
        center.getPendingNotificationRequests { requests in
            let ids = requests.filter { ($0.content.userInfo["kind"] as? String) == "backup" }
                .map { $0.identifier }
            self.center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    func notifyResult(accountID: UUID, accountName: String, result: GrabResult, imageURL: String = "") {
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.userInfo = ["accountID": accountID.uuidString, "kind": "result"]
        switch result {
        case .success(let title, _):
            content.title = "\(accountName) · 🎉 抢到了！"
            content.body = "恭喜抢到了：\(title)\n点此打开该账号的任务中心，立即去提交订单"
        case .orderUnknown(let msg):
            content.title = "\(accountName) · 结果待确认"
            content.body = msg
        case .sessionInvalid:
            content.title = "\(accountName) · Cookie 已过期"
            content.body = "请重新登录获取"
        case .stopKeyword(let kw):
            content.title = "\(accountName) · 已停止抢购"
            content.body = "命中「\(kw)」，请换商品重试"
        case .timeout:
            content.title = "\(accountName) · 未抢到"
            content.body = "抢购时长已到，本次未抢到"
        case .cancelled:
            content.title = "\(accountName) · 已停止"
            content.body = "已手动停止本次任务"
        case .error(let msg):
            content.title = "\(accountName) · 任务异常"
            content.body = msg
        }
        let req = UNNotificationRequest(identifier: "result-\(UUID().uuidString)",
                                        content: content, trigger: nil)
        center.add(req) { _ in }
        if !imageURL.isEmpty, let url = URL(string: imageURL) {
            attachImage(url, to: req.identifier, content: content)
        }
    }

    private func attachImage(_ url: URL, to identifier: String, content: UNMutableNotificationContent) {
        var req = URLRequest(url: url)
        req.setValue(DXConfig.referer, forHTTPHeaderField: "Referer")
        req.setValue(DXConfig.origin, forHTTPHeaderField: "Origin")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data else { return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dx_notify_\(UUID().uuidString).jpg")
            try? data.write(to: tmp)
            guard let attachment = try? UNNotificationAttachment(identifier: "img", url: tmp, options: nil) else { return }
            content.attachments = [attachment]
            let updated = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(updated) { _ in
                try? FileManager.default.removeItem(at: tmp)
            }
        }.resume()
    }

    private func backupID(_ accountID: UUID) -> String { "backup-\(accountID.uuidString)" }
}

final class DXNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["accountID"] as? String,
           let uuid = UUID(uuidString: id) {
            NotificationCenter.default.post(name: .dxOpenTaskCenter, object: uuid)
        }
        completionHandler()
    }
}

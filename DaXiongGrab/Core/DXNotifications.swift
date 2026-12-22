@preconcurrency import Foundation
@preconcurrency import UserNotifications

extension Notification.Name {
    static let dxOpenTaskCenter = Notification.Name("dxOpenTaskCenter")
    /// 抢购结果的应用内弹窗（系统通知未授权时也能看到结果）
    static let dxResultNotice = Notification.Name("dxResultNotice")
}

struct DXResultNotice: Identifiable {
    let id = UUID()
    let accountID: UUID
    let title: String
    let body: String
    let isSuccess: Bool
}

/// 本地通知：定时兜底提醒（即使进程被系统杀掉也能到点提醒）+ 抢购结果通知。
@MainActor
final class DXNotifications {
    static let shared = DXNotifications()
    private let center = UNUserNotificationCenter.current()
    private(set) var authorized = false

    func requestAuthorization() {
        center.getNotificationSettings { [weak self] settings in
            Task { @MainActor in
                self?.authorized = settings.authorizationStatus == .authorized
            }
            guard settings.authorizationStatus == .notDetermined else { return }
            self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                Task { @MainActor in self?.authorized = granted }
            }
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
        let title: String
        let body: String
        switch result {
        case .success(let itemTitle, _):
            title = "\(accountName) · 🎉 抢到了！"
            body = "恭喜抢到了：\(itemTitle)\n点此打开该账号的任务中心，立即去提交订单"
        case .orderUnknown(let msg):
            title = "\(accountName) · 结果待确认"
            body = msg
        case .sessionInvalid:
            title = "\(accountName) · Cookie 已过期"
            body = "请重新登录获取"
        case .stopKeyword(let kw):
            title = "\(accountName) · 已停止抢购"
            body = "命中「\(kw)」，请换商品重试"
        case .timeout:
            title = "\(accountName) · 未抢到"
            body = "抢购时长已到，本次未抢到"
        case .cancelled:
            title = "\(accountName) · 已停止"
            body = "已手动停止本次任务"
        case .error(let msg):
            title = "\(accountName) · 任务异常"
            body = msg
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["accountID": accountID.uuidString, "kind": "result"]
        if case .success = result {
            content.interruptionLevel = .timeSensitive
        }
        let identifier = "result-\(UUID().uuidString)"
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(req) { [weak self] error in
            if error != nil {
                Task { @MainActor in self?.requestAuthorization() }
            }
        }

        // 抢到 / 待确认时前台同步弹窗，避免未授权通知或系统拦截时错过结果
        let showInAppAlert: Bool
        switch result {
        case .success, .orderUnknown: showInAppAlert = true
        default: showInAppAlert = false
        }
        if showInAppAlert {
            let notice = DXResultNotice(accountID: accountID, title: title, body: body,
                                        isSuccess: { if case .success = result { return true }; return false }())
            NotificationCenter.default.post(name: .dxResultNotice, object: notice)
        }

        if !imageURL.isEmpty, let url = URL(string: imageURL) {
            attachImage(url, to: identifier, title: title, body: body,
                        accountID: accountID.uuidString, timeSensitive: { if case .success = result { return true }; return false }())
        }
    }

    private func attachImage(_ url: URL, to identifier: String, title: String, body: String,
                             accountID: String, timeSensitive: Bool) {
        var req = URLRequest(url: url)
        req.setValue(DXConfig.referer, forHTTPHeaderField: "Referer")
        req.setValue(DXConfig.origin, forHTTPHeaderField: "Origin")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data else { return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dx_notify_\(UUID().uuidString).jpg")
            try? data.write(to: tmp)
            guard let attachment = try? UNNotificationAttachment(identifier: "img", url: tmp, options: nil) else {
                try? FileManager.default.removeItem(at: tmp)
                return
            }
            let updatedContent = UNMutableNotificationContent()
            updatedContent.title = title
            updatedContent.body = body
            updatedContent.sound = .default
            updatedContent.userInfo = ["accountID": accountID, "kind": "result"]
            updatedContent.interruptionLevel = timeSensitive ? .timeSensitive : .active
            updatedContent.attachments = [attachment]
            let updated = UNNotificationRequest(identifier: identifier, content: updatedContent, trigger: nil)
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

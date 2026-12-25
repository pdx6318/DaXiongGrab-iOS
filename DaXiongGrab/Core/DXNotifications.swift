@preconcurrency import Foundation
@preconcurrency import UserNotifications

extension Notification.Name {
    static let dxOpenTaskCenter = Notification.Name("dxOpenTaskCenter")
    /// 抢购结果的应用内弹窗（系统通知未授权时也能看到结果）
    static let dxResultNotice = Notification.Name("dxResultNotice")
    /// 点击关键词提醒通知 → 切到「设置」标签
    static let dxOpenAlerts = Notification.Name("dxOpenAlerts")
}

struct DXResultNotice: Identifiable {
    let id = UUID()
    let accountID: UUID
    let title: String
    let body: String
    let isSuccess: Bool
}

/// 本地通知：定时兜底提醒（即使进程被系统杀掉也能到点提醒）+ 抢购结果通知 + 关键词提醒。
/// 所有通知都附带打包进来的小熊图标作为附件（`dx_notify_icon.png`），
/// 即便系统缓存了旧的应用图标，通知里也能看到新的卡通熊图标。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
final class DXNotifications {
    static let shared = DXNotifications()
    private let center = UNUserNotificationCenter.current()
    private(set) var authorized = false

    func requestAuthorization() {
        center.getNotificationSettings { [weak self] settings in
            #if TUNNEL_EXTENSION
            Task { @DXEngineActor in
                self?.authorized = settings.authorizationStatus == .authorized
            }
            #else
            Task { @MainActor in
                self?.authorized = settings.authorizationStatus == .authorized
            }
            #endif
            guard settings.authorizationStatus == .notDetermined else { return }
            self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in self?.authorized = granted }
                #else
                Task { @MainActor in self?.authorized = granted }
                #endif
            }
        }
    }

    func scheduleBackup(for job: ScheduledJob, accountName: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(accountName) · 大熊抢购即将开始"
        content.body = "\(job.productTitle.isEmpty ? "商品 " + job.productID : job.productTitle) 即将开抢。若未自动执行，点此通知打开 App 立即补抢"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = [
            "accountID": job.accountID.uuidString,
            "startAt": job.startServerAt,
            "kind": "backup",
            "navigate": "catchup"
        ]

        let fireDate = DXClock.shared.localDate(fromServerMs: job.targetServerAt)
        let interval = fireDate.timeIntervalSinceNow
        guard interval > 1 else { return }
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let req = UNNotificationRequest(identifier: backupID(job), content: content, trigger: trigger)
        center.add(req) { _ in
            if let tmpIcon = tmpIcon { try? FileManager.default.removeItem(at: tmpIcon) }
        }
    }

    func cancelBackup(_ job: ScheduledJob) {
        center.removePendingNotificationRequests(withIdentifiers: [backupID(job)])
    }

    /// 取消某账号全部定时提醒（可能同时有 2 条）
    func cancelBackup(accountID: UUID) {
        let key = accountID.uuidString
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.filter {
                ($0.content.userInfo["kind"] as? String) == "backup"
                    && ($0.content.userInfo["accountID"] as? String) == key
            }.map { $0.identifier }
            guard !ids.isEmpty else { return }
            self?.center.removePendingNotificationRequests(withIdentifiers: ids)
        }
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
        case .soldOut(let msg):
            title = "\(accountName) · 未抢到"
            body = (msg.isEmpty ? "任务抢光了，下次再来吧" : msg) + "\n本次任务已结束"
        case .timeout:
            title = "\(accountName) · 未抢到"
            body = "抢购时长已到，本次未抢到"
        case .cancelled:
            title = "\(accountName) · 已停止"
            body = "已手动停止本次任务"
        case .error(let msg):
            title = "\(accountName) · 任务异常"
            body = msg
        case .accountLimit(let limit):
            title = "\(accountName) · 近30天抢购已达上限"
            body = "\(limit.message)\n该账号在 \(limit.untilDateText) 前不参与抢购/定时/自动定时"
        }

        let isSuccessResult: Bool
        if case .success = result { isSuccessResult = true } else { isSuccessResult = false }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        // 只有抢购成功的结果通知允许点击后跳转到该账号的任务中心；未抢到 / 已抢光 / 异常等只展示不跳转
        content.userInfo = [
            "accountID": accountID.uuidString,
            "kind": "result",
            "navigate": isSuccessResult ? "task" : "none"
        ]
        if isSuccessResult {
            content.interruptionLevel = .timeSensitive
        }
        // 默认带上小熊图标；若有商品图，下面 attachImage 会用商品图替换附件
        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        let identifier = "result-\(UUID().uuidString)"
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(req) { [weak self] error in
            if let tmpIcon = tmpIcon { try? FileManager.default.removeItem(at: tmpIcon) }
            if error != nil {
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in self?.requestAuthorization() }
                #else
                Task { @MainActor in self?.requestAuthorization() }
                #endif
            }
        }

        // 抢到 / 待确认时前台同步弹窗，避免未授权通知或系统拦截时错过结果
        let showInAppAlert: Bool
        switch result {
        case .success, .orderUnknown: showInAppAlert = true
        default: showInAppAlert = false
        }
        if showInAppAlert {
            let notice = DXResultNotice(accountID: accountID, title: title, body: body, isSuccess: isSuccessResult)
            NotificationCenter.default.post(name: .dxResultNotice, object: notice)
        }

        var fullImage = imageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fullImage.isEmpty && !fullImage.hasPrefix("http") {
            fullImage = DXConfig.baseURL + (fullImage.hasPrefix("/") ? "" : "/") + fullImage
        }
        if !fullImage.isEmpty, let url = URL(string: fullImage) {
            attachImage(url, to: identifier, title: title, body: body,
                        accountID: accountID.uuidString, timeSensitive: isSuccessResult,
                        navigateOnTap: isSuccessResult)
        }
    }

    // MARK: - 关键词提醒

    /// 关键词命中的「即将开始」商品：本地通知（附小熊图标）
    func notifyKeywordMatches(_ matches: [DXAlertMatch], totalMatched: Int, keywords: [String],
                              autoLines: [String] = []) {
        guard let first = matches.first else { return }
        let content = UNMutableNotificationContent()
        if matches.count == 1 {
            content.title = "关键词提醒 · \(first.title)"
        } else {
            content.title = "关键词提醒 · \(totalMatched) 个商品即将开始"
        }
        var lines: [String] = []
        for m in matches.prefix(5) {
            let time = m.startAtMs > 0 ? "\(DXConfig.formatProductStart(m.startAtMs)) 开始" : "开始时间待定"
            lines.append("• \(m.title)（\(time)）")
        }
        if matches.count > 5 {
            lines.append("…共 \(totalMatched) 个，关键词：\(keywords.joined(separator: "、"))")
        }
        if !autoLines.isEmpty {
            lines.append("🤖 已自动定时：\(autoLines.prefix(3).joined(separator: "；"))")
        }
        content.body = lines.joined(separator: "\n")
        content.sound = .default
        content.threadIdentifier = "dx-keyword"
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["kind": "keyword"]

        var tmpIcon: URL?
        if let (attachment, tmp) = makeBundledIconAttachment() {
            content.attachments = [attachment]
            tmpIcon = tmp
        }
        let suffix = UUID().uuidString.prefix(6)
        let identifier = "keyword-\(Int(Date().timeIntervalSince1970))-\(suffix)"
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(req) { [weak self] error in
            if let tmpIcon = tmpIcon { try? FileManager.default.removeItem(at: tmpIcon) }
            if error != nil {
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in self?.requestAuthorization() }
                #else
                Task { @MainActor in self?.requestAuthorization() }
                #endif
            }
        }
    }

    // MARK: - 附件

    /// 把打包进来的小熊图标复制到临时目录并包装成通知附件（系统添加通知时会移动该文件，不能直接引用 Bundle 内路径）
    private func makeBundledIconAttachment() -> (UNNotificationAttachment, URL)? {
        guard let src = Bundle.main.url(forResource: "dx_notify_icon", withExtension: "png") else { return nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dx_notify_icon_\(UUID().uuidString).png")
        do {
            try FileManager.default.copyItem(at: src, to: tmp)
            let attachment = try UNNotificationAttachment(identifier: "dx-icon", url: tmp, options: nil)
            return (attachment, tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
    }

    private func attachImage(_ url: URL, to identifier: String, title: String, body: String,
                             accountID: String, timeSensitive: Bool, navigateOnTap: Bool) {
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
            updatedContent.userInfo = [
                "accountID": accountID,
                "kind": "result",
                "navigate": navigateOnTap ? "task" : "none"
            ]
            updatedContent.interruptionLevel = timeSensitive ? .timeSensitive : .active
            updatedContent.attachments = [attachment]
            let updated = UNNotificationRequest(identifier: identifier, content: updatedContent, trigger: nil)
            UNUserNotificationCenter.current().add(updated) { _ in
                try? FileManager.default.removeItem(at: tmp)
            }
        }.resume()
    }

    private func backupID(_ job: ScheduledJob) -> String { "backup-\(job.id)" }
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
        let info = response.notification.request.content.userInfo
        let kind = (info["kind"] as? String) ?? ""
        let module = (info["module"] as? String) ?? (kind.hasPrefix("sl_") ? "sl" : "dx")
        if kind == "keyword" {
            NotificationCenter.default.post(name: .dxOpenAlerts, object: nil)
        } else if kind == "backup" {
            // 定时提醒通知：App 被上划关闭时进程已终止，点通知拉起 App 后立即补抢（开抢后 30 秒内有效）
            if let id = (info["accountID"] as? String).flatMap({ UUID(uuidString: $0) }) {
                let startAt = (info["startAt"] as? NSNumber)?.int64Value ?? 0
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in
                    DXScheduler.shared.catchUpFromNotification(accountID: id, startAt: startAt)
                }
                #else
                Task { @MainActor in
                    DXScheduler.shared.catchUpFromNotification(accountID: id, startAt: startAt)
                }
                #endif
            }
        } else if module == "sl" {
            let accID = (info["accountID"] as? String).flatMap { UUID(uuidString: $0) }
            let orderId = (info["orderId"] as? String) ?? ""
            if kind == "sl_grab_success" || kind == "sl_pending" {
                let target = SLNotificationTarget(accountID: accID, orderId: orderId, kind: kind)
                #if TUNNEL_EXTENSION
                Task { @DXEngineActor in
                    SLPendingRouter.shared.receive(target)
                    NotificationCenter.default.post(name: .slSelectTab, object: nil)
                }
                #else
                Task { @MainActor in
                    SLPendingRouter.shared.receive(target)
                    NotificationCenter.default.post(name: .slSelectTab, object: nil)
                }
                #endif
            } else {
                Task {
                    NotificationCenter.default.post(name: .slSelectTab, object: nil)
                }
            }
        } else if kind == "result",
                  (info["navigate"] as? String) == "task",
                  let id = info["accountID"] as? String, let uuid = UUID(uuidString: id) {
            // 仅「抢购成功」通知点击后跳到做任务页面；未抢到 / 抢光 / 异常等通知点击不跳转
            NotificationCenter.default.post(name: .dxOpenTaskCenter, object: uuid)
        }
        completionHandler()
    }
}

@preconcurrency import Foundation
@preconcurrency import UserNotifications
#if !TUNNEL_EXTENSION
import Observation
#endif

extension Notification.Name {
    static let dxOpenTaskCenter = Notification.Name("dxOpenTaskCenter")
    /// 抢购结果的应用内弹窗（系统通知未授权时也能看到结果）
    static let dxResultNotice = Notification.Name("dxResultNotice")
    /// 点击关键词提醒通知 → 切到「设置」标签
    static let dxOpenAlerts = Notification.Name("dxOpenAlerts")
    /// 点击「VPN 通道已关闭」通知 → 切到设置页并定位到后台保活开关
    static let dxOpenKeepAlive = Notification.Name("dxOpenKeepAlive")
}

struct DXResultNotice: Identifiable {
    let id = UUID()
    let accountID: UUID
    let title: String
    let body: String
    let isSuccess: Bool
}

#if !TUNNEL_EXTENSION
/// 通知点击深链路由：点击通知时 App 可能刚冷启动或设置页尚未创建，
/// 先把「切到设置 + 定位保活开关」的意图暂存，再由根标签页 / 设置页各自消费，避免通知事件 Lost。
@MainActor
@Observable
final class DXDeepLinkRouter {
    static let shared = DXDeepLinkRouter()
    private(set) var keepAliveToken: Int = 0
    private var keepAliveTabPending = false
    private var keepAliveFocusPending = false

    func requestKeepAlive() {
        keepAliveToken &+= 1
        keepAliveTabPending = true
        keepAliveFocusPending = true
    }

    /// 是否还有待消费的「点击 VPN 关闭通知直达保活开关」意图
    var hasPendingKeepAlive: Bool { keepAliveTabPending || keepAliveFocusPending }

    /// 清除待处理意图（通知点击已由设置页处理）
    func clearKeepAlivePending() {
        keepAliveTabPending = false
        keepAliveFocusPending = false
    }

    /// 根标签页消费一次：是否切换到「设置」标签
    func takeKeepAliveTab() -> Bool {
        guard keepAliveTabPending else { return false }
        keepAliveTabPending = false
        return true
    }

    /// 设置页消费一次：是否展开、高亮并滚动到「后台保活（三选一）」
    func takeKeepAliveFocus() -> Bool {
        guard keepAliveFocusPending else { return false }
        keepAliveFocusPending = false
        return true
    }
}
#endif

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
    private(set) var authorized = false

    /// 只在主 App 申请通知权限：扩展进程读到的授权状态固定是 .notDetermined，
    /// 在扩展里调用 requestAuthorization 不会弹窗，反而可能干扰主 App 的授权状态。
    func requestAuthorization() {
        #if TUNNEL_EXTENSION
        return
        #else
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            Task { @MainActor in
                self?.authorized = settings.authorizationStatus == .authorized
            }
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                Task { @MainActor in self?.authorized = granted }
            }
        }
        #endif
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
        UNUserNotificationCenter.current().add(req) { _ in
            if let tmpIcon = tmpIcon { try? FileManager.default.removeItem(at: tmpIcon) }
        }
    }

    func cancelBackup(_ job: ScheduledJob) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [backupID(job)])
    }

    /// 取消某账号全部定时提醒（可能同时有 2 条）
    func cancelBackup(accountID: UUID) {
        let key = accountID.uuidString
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            let ids = requests.filter {
                ($0.content.userInfo["kind"] as? String) == "backup"
                    && ($0.content.userInfo["accountID"] as? String) == key
            }.map { $0.identifier }
            guard !ids.isEmpty else { return }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    func cancelAllBackups() {
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            let ids = requests.filter { ($0.content.userInfo["kind"] as? String) == "backup" }
                .map { $0.identifier }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    /// VPN 通道被外部关闭（含主 App 被划掉后由其他 VPN 抢占）时的提醒。
    /// 主 App 与隧道扩展共用同一个去重键，只会弹一条。
    func notifyVPNDisabled() {
        DXLocalNotifier.postVPNDisabled()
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

        // 单条通知一次投递：不再异步补图二次 add（同一 identifier 再次 add 会触发重复横幅）
        _ = DXLocalNotifier.post(
            title: title,
            body: body,
            identifier: "result-\(accountID.uuidString)-\(abs(title.hashValue))",
            dedupeKey: "result-\(accountID.uuidString)-\(title)",
            dedupeWindow: 150,
            userInfo: [
                "accountID": accountID.uuidString,
                "kind": "result",
                "navigate": isSuccessResult ? "task" : "none"
            ],
            threadIdentifier: "dx-result",
            timeSensitive: isSuccessResult
        )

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
        _ = imageURL
    }

    // MARK: - 关键词提醒

    /// 关键词命中的「即将开始」商品：本地通知（附小熊图标）
    func notifyKeywordMatches(_ matches: [DXAlertMatch], totalMatched: Int, keywords: [String],
                              autoLines: [String] = []) {
        guard let first = matches.first else { return }
        let title: String
        if matches.count == 1 {
            title = "关键词提醒 · \(first.title)"
        } else {
            title = "关键词提醒 · \(totalMatched) 个商品即将开始"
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
        let matchKey = matches.map { $0.tId }.sorted().prefix(5).joined(separator: ",")
        _ = DXLocalNotifier.post(
            title: title,
            body: lines.joined(separator: "\n"),
            identifier: "keyword-\(abs(matchKey.hashValue))",
            dedupeKey: "keyword-\(matchKey)",
            dedupeWindow: 180,
            userInfo: ["kind": "keyword"],
            threadIdentifier: "dx-keyword",
            timeSensitive: true
        )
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
        } else if kind == "vpn_disabled" {
            // 点击「VPN 通道已关闭」通知：打开 App 后直达后台保活（三选一）开关
            // 通过深链路由暂存意图，兼容冷启动 / 设置页尚未创建的情况
            #if TUNNEL_EXTENSION
            NotificationCenter.default.post(name: .dxOpenKeepAlive, object: nil)
            #else
            Task { @MainActor in
                DXDeepLinkRouter.shared.requestKeepAlive()
            }
            #endif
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

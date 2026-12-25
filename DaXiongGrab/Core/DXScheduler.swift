import Foundation
import SwiftUI

/// 账号卡片点「定时运行」后的校验结果
enum DXScheduleCheckResult: Equatable {
    /// 已通过账号可见性校验并开始定时（或已到点直接运行）
    case scheduled
    /// 没有可复用的已选商品，需要打开商品列表选商品
    case needPick
    /// 被拦下，附带要提示给用户的文案
    case blocked(String)
    case ignored
}

/// 定时与抢购调度中心：对齐安卓 GrabScheduler + GrabService 的核心口径。
/// 开抢前 2 秒启动、提前 5 分钟重校时钟、开抢前 8 秒复验 Cookie、迟到 1 秒放弃、静音音频保活。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class DXScheduler {
    static let shared = DXScheduler()

    var runningAccountIDs: Set<UUID> = []
    /// 等待中的定时任务 id（一个账号最多 2 条）
    var waitingJobIDs: Set<String> = []
    /// 有任意待执行定时的账号（供界面统计）
    var waitingAccountIDs: Set<UUID> {
        Set(waitingJobIDs.compactMap { DXStore.shared.job(id: $0)?.accountID })
    }
    var waitingJobCount: Int { waitingJobIDs.count }
    var keepAliveActive: Bool = false

    /// key = ScheduledJob.id（账号 + 触发时间）
    private var waitTasks: [String: Task<Void, Never>] = [:]
    private var engineTasks: [UUID: Task<Void, Never>] = [:]
    private var bootstrapped = false

    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        DXStore.shared.pruneExpiredGrabLimits()
        DXNotifications.shared.requestAuthorization()
        restoreJobs()
        syncKeepAlive()
        DXKeywordAlerts.shared.bootstrap()
        SLScheduler.shared.bootstrap()
    }

    /// 授权失效（到期 / 停用 / 作废）时由授权闸门调用：停止全部定时等待与抢购引擎，清空定时任务
    func cancelAllForLicenseLock() {
        for (_, task) in waitTasks { task.cancel() }
        waitTasks.removeAll()
        waitingJobIDs.removeAll()
        DXNotifications.shared.cancelAllBackups()
        let engines = Array(engineTasks.keys)
        for id in engines {
            engineTasks[id]?.cancel()
            engineTasks.removeValue(forKey: id)
            DXGrabEngine.cancel(accountID: id)
        }
        for id in Array(runningAccountIDs) where !engines.contains(id) {
            DXGrabEngine.cancel(accountID: id)
        }
        var touched = false
        DXStore.shared.removeAllJobs()
        for id in Set(engines + Array(runningAccountIDs)) {
            if var acc = DXStore.shared.account(id),
               acc.state == .scheduled || acc.state == .waiting || acc.state == .running {
                acc.state = .stopped
                acc.targetServerAt = 0
                DXStore.shared.updateAccount(acc)
                touched = true
            }
        }
        for acc in DXStore.shared.accounts where acc.state == .scheduled || acc.state == .waiting || acc.state == .running {
            if var a = DXStore.shared.account(acc.id) {
                a.state = .stopped
                a.targetServerAt = 0
                DXStore.shared.updateAccount(a)
                touched = true
            }
        }
        runningAccountIDs.removeAll()
        // 允许重新激活后再次 bootstrap 恢复保活等
        bootstrapped = false
        if touched {
            DXStore.shared.log("系统", "⛔ 授权已失效，已停止全部定时与抢购任务")
            DXStore.shared.save()
        }
        syncKeepAlive()
    }

    // MARK: - 启动恢复

    private func restoreJobs() {
        let now = DXClock.shared.nowServerMs()
        let allJobs = DXStore.shared.jobs.sorted { $0.targetServerAt < $1.targetServerAt }
        if DXTunnelMode.isTakeover {
            // VPN 隧道接管期间：主 App 只登记等待集合供界面显示，真正的等待与抢购由隧道扩展进程执行
            for job in allJobs {
                guard let account = DXStore.shared.account(job.accountID) else {
                    DXStore.shared.removeJob(job)
                    continue
                }
                if !runningAccountIDs.contains(job.accountID), account.state != .running {
                    var a = account
                    a.state = .scheduled
                    a.targetServerAt = job.targetServerAt
                    DXStore.shared.updateAccount(a)
                }
                waitingJobIDs.insert(job.id)
            }
            return
        }
        for job in allJobs {
            guard var account = DXStore.shared.account(job.accountID) else {
                DXStore.shared.removeJob(job)
                continue
            }
            if let limit = DXStore.shared.grabLimit(accountID: job.accountID) {
                DXStore.shared.removeJob(job)
                if DXStore.shared.jobs(for: job.accountID).isEmpty {
                    account.state = .limited
                    account.targetServerAt = 0
                    account.statusNote = limit.message
                    DXStore.shared.updateAccount(account)
                }
                DXStore.shared.log(DXStore.shared.displayName(account),
                                   "⛔ 账号近30天抢购已达上限，已取消其定时任务（\(limit.untilDateText) 前不参与抢购）")
                continue
            }
            let startAt = job.startServerAt
            if job.targetServerAt < now - DXConfig.lateGraceMs {
                // 已过触发点：若仍在开抢后补抢窗口内（例如被上划关闭后点提醒通知 / 重新打开 App），立即补抢
                if now <= startAt + DXConfig.catchUpWindowMs {
                    if tryCatchUp(job, reason: "应用重新打开") { continue }
                }
                DXStore.shared.removeJob(job)
                let remaining = DXStore.shared.jobs(for: job.accountID)
                if let next = remaining.first {
                    account.state = .scheduled
                    account.targetServerAt = next.targetServerAt
                } else {
                    account.state = .stopped
                    account.targetServerAt = 0
                    account.statusNote = "未执行：应用未运行或已被上划关闭"
                }
                DXStore.shared.updateAccount(account)
                DXStore.shared.log(DXStore.shared.displayName(account),
                                   "定时 \(DXConfig.formatClock(job.targetServerAt)) 未能启动（应用未运行或超过 1 秒宽限），已复位")
                continue
            }
            if !runningAccountIDs.contains(job.accountID) {
                account.state = .scheduled
                account.targetServerAt = DXStore.shared.jobs(for: job.accountID).first?.targetServerAt ?? job.targetServerAt
                DXStore.shared.updateAccount(account)
            }
            waitingJobIDs.insert(job.id)
            startWaitTask(job)
        }
    }

    // MARK: - 补抢（被上划关闭后点击提醒通知 / 重新打开 App）

    /// 点击定时提醒通知：找到对应定时任务并立即补抢（开抢后 30 秒内有效）
    func catchUpFromNotification(accountID: UUID, startAt: Int64) {
        guard LicenseManager.shared.status.isActive else { return }
        let name = DXStore.shared.account(accountID).map { DXStore.shared.displayName($0) } ?? "账号"
        if runningAccountIDs.contains(accountID) {
            DXStore.shared.logSystem("保活", "点击定时提醒通知：账号 \(name) 已在抢购中")
            return
        }
        guard let job = DXStore.shared.jobs(for: accountID).first(where: { $0.startServerAt == startAt }) else {
            DXStore.shared.logSystem("保活", "点击定时提醒通知：没有匹配的待执行定时任务（可能已执行或已取消）")
            return
        }
        DXStore.shared.logSystem("保活", "点击定时提醒通知：尝试为 \(name) 立即补抢「\(job.productTitle.isEmpty ? job.productID : job.productTitle)」")
        if !tryCatchUp(job, reason: "点击定时提醒通知") {
            DXStore.shared.log(name, "点击通知时已超过补抢时限（开抢后 \(DXConfig.catchUpWindowMs / 1000) 秒），本次未补抢")
            DXNotifications.shared.cancelBackup(job)
        }
    }

    /// 立即按已保存的定时任务发起抢购；返回是否成功进入抢购 / 已处理
    @discardableResult
    private func tryCatchUp(_ job: ScheduledJob, reason: String) -> Bool {
        let now = DXClock.shared.nowServerMs()
        let startAt = job.startServerAt
        guard now <= startAt + DXConfig.catchUpWindowMs else { return false }
        guard var account = DXStore.shared.account(job.accountID) else {
            DXStore.shared.removeJob(job)
            return true
        }
        let name = DXStore.shared.displayName(account)
        if let limit = DXStore.shared.grabLimit(accountID: job.accountID) {
            DXStore.shared.removeJob(job)
            cancelWaitTask(job)
            DXStore.shared.log(name, "⛔ 无法补抢：\(limitBlockNote(limit))")
            return true
        }
        guard account.hasSession, let session = DXConfig.extractSessionValue(account.session) else {
            DXStore.shared.removeJob(job)
            cancelWaitTask(job)
            DXStore.shared.log(name, "无法补抢：尚未登录或 Cookie 格式不正确")
            return true
        }
        // 取消该任务的等待与提醒，只移除这一条定时（同账号的另一条定时保留）
        cancelWaitTask(job)
        DXNotifications.shared.cancelBackup(job)
        DXStore.shared.removeJob(job)
        if runningAccountIDs.contains(job.accountID) {
            DXStore.shared.log(name, "\(reason)：该账号正在抢购中，跳过本次补抢")
            return true
        }
        let remaining = DXStore.shared.jobs(for: job.accountID)
        if !remaining.isEmpty {
            DXStore.shared.log(DXStore.shared.displayName(account),
                               "队列中还有 \(remaining.count) 个定时任务，本次结束后按时间顺序继续执行")
        }
        account.state = .running
        account.targetServerAt = 0
        DXStore.shared.updateAccount(account)
        runningAccountIDs.insert(job.accountID)
        let lateMs = now - startAt
        let lateText: String
        if lateMs <= 0 {
            lateText = "距开抢还有 \(String(format: "%.1f", Double(-lateMs) / 1000)) 秒"
        } else {
            lateText = "开抢后 \(String(format: "%.1f", Double(lateMs) / 1000)) 秒"
        }
        let title = job.productTitle.isEmpty ? "商品 \(job.productID)" : job.productTitle
        DXStore.shared.log(name, "\(DXClock.shared.stamp()) \(reason)：定时 \(DXConfig.formatClock(job.targetServerAt)) 已过点，立即补抢「\(title)」（\(lateText)）")
        DXStore.shared.logSystem("保活", "\(reason)：为 \(name) 补抢「\(title)」（\(lateText)）")
        syncKeepAlive()
        launchEngine(accountID: job.accountID, session: session, name: name, productID: job.productID, startAtMs: job.startServerAt)
        return true
    }

    // MARK: - 定时 / 立即运行 / 停止

    private func limitBlockNote(_ limit: DXGrabLimit) -> String {
        "该账号近30天抢购已达上限，\(limit.untilDateText) 前不参与抢购/定时"
    }

    /// 从 0元购预告列表点选商品后定时（开抢前 2 秒）。同一账号最多同时 2 条定时（按时间先后执行），
    /// 同一触发时刻不允许重复。返回是否成功加入队列。
    /// priority = true 表示来自「关键词命中自动定时」：优先定时，不占每账号 2 个手动定时的上限，
    /// 仍按开抢时间排序（队列内部始终按 targetServerAt 升序执行）。
    @discardableResult
    func schedule(accountID: UUID, product: Product, priority: Bool = false) -> Bool {
        guard var account = DXStore.shared.account(accountID) else { return false }
        let name = DXStore.shared.displayName(account)
        if let limit = DXStore.shared.grabLimit(accountID: accountID) {
            DXStore.shared.log(name, "⛔ 无法定时：\(limitBlockNote(limit))")
            return false
        }
        guard account.hasSession else {
            DXStore.shared.log(name, "无法定时：尚未登录，请先点击「登录」获取 Cookie")
            return false
        }
        guard product.startAtMs > 0 else {
            DXStore.shared.log(name, "无法定时：商品缺少开抢时间")
            return false
        }
        if runningAccountIDs.contains(accountID) || account.state == .running {
            DXStore.shared.log(name, "无法定时：该账号正在抢购中，请等待本次任务结束")
            return false
        }
        let target = product.startAtMs - DXConfig.earlyMs
        let existing = DXStore.shared.jobs(for: accountID)
        let manualCount = existing.filter { !$0.isPriority }.count
        if !priority && manualCount >= 2 {
            DXStore.shared.log(name, "无法定时：每个账号最多同时 2 个手动定时任务（已有 \(manualCount) 个），请先取消一个")
            return false
        }
        if existing.contains(where: { $0.productID == product.tId && ($0.startServerAt == product.startAtMs || $0.targetServerAt == target) }) {
            DXStore.shared.log(name, "无法定时：该账号在 \(DXConfig.formatClock(product.startAtMs)) 已有同一商品的定时，已跳过")
            return false
        }
        if existing.contains(where: { $0.targetServerAt == target }) {
            DXStore.shared.log(name, "无法定时：该账号在 \(DXConfig.formatClock(product.startAtMs)) 开抢已有定时，请换一个时间")
            return false
        }
        account.productId = product.tId
        account.productTitle = product.title
        account.productStartAt = product.startAtMs
        DXStore.shared.updateAccount(account)

        if target <= DXClock.shared.nowServerMs() + 200 {
            runNow(accountID: accountID)
            return true
        }
        let job = ScheduledJob(accountID: accountID,
                               label: name,
                               productID: product.tId,
                               productTitle: product.title,
                               targetServerAt: target,
                               durationSec: DXConfig.durationSec,
                               createdAt: Date(),
                               priority: priority ? true : nil)
        DXStore.shared.setJob(job)
        let queue = DXStore.shared.jobs(for: accountID)
        account.state = .scheduled
        account.targetServerAt = queue.first?.targetServerAt ?? target
        DXStore.shared.updateAccount(account)
        waitingJobIDs.insert(job.id)
        DXNotifications.shared.scheduleBackup(for: job, accountName: job.label)
        if priority {
            DXStore.shared.log(job.label, "已为 \(job.label) 关键词优先定时：\(DXConfig.formatClock(product.startAtMs)) 开抢（提前 \(DXConfig.earlySec) 秒，\(DXConfig.formatClock(target)) 启动）· 队列共 \(queue.count) 项")
        } else {
            DXStore.shared.log(job.label, "已为 \(job.label) 定时：\(DXConfig.formatClock(product.startAtMs)) 开抢（提前 \(DXConfig.earlySec) 秒，\(DXConfig.formatClock(target)) 启动）· 手动队列 \(manualCount + 1)/2")
        }
        startWaitTask(job)
        syncKeepAlive()
        return true
    }

    /// 定时前先用该账号 Cookie 校验它能否看到已选商品（站点带账号 Cookie 会过滤商品，看不到的也抢不了）；
    /// 通过后复用已选商品定时，否则给出拦截原因。返回 .needPick 表示需要打开商品列表选商品。
    func scheduleSelectedChecked(accountID: UUID) async -> DXScheduleCheckResult {
        guard let account = DXStore.shared.account(accountID) else { return .ignored }
        let name = DXStore.shared.displayName(account)
        if let limit = DXStore.shared.grabLimit(accountID: accountID) {
            DXStore.shared.log(name, "⛔ 无法定时运行：\(limitBlockNote(limit))")
            return .blocked(limitBlockNote(limit))
        }
        let productID = account.productId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account.hasSession, !productID.isEmpty, account.productStartAt > 0,
              account.productStartAt - DXConfig.earlyMs >= DXClock.shared.nowServerMs() - 1000 else {
            return .needPick
        }
        let target = account.productStartAt - DXConfig.earlyMs
        if runningAccountIDs.contains(accountID) || account.state == .running {
            let msg = "该账号正在抢购中，请等待本次任务结束"
            DXStore.shared.log(name, "无法定时：\(msg)")
            return .blocked(msg)
        }
        let existing = DXStore.shared.jobs(for: accountID)
        if existing.count >= 2 {
            let msg = "该账号已有 2 个定时任务，请先取消一个"
            DXStore.shared.log(name, "无法定时：\(msg)")
            return .blocked(msg)
        }
        if existing.contains(where: { $0.targetServerAt == target }) {
            let msg = "该账号在 \(DXConfig.formatClock(account.productStartAt)) 开抢已有定时"
            DXStore.shared.log(name, "无法定时：\(msg)")
            return .blocked(msg)
        }
        let sellType = account.productStartAt <= DXClock.shared.nowServerMs() ? 1 : 2
        let vis = await DXAPI.checkProductVisibility(session: account.session,
                                                    productID: productID,
                                                    title: account.productTitle,
                                                    sellType: sellType)
        guard DXStore.shared.account(accountID) != nil else { return .ignored }
        switch vis {
        case .visible:
            let p = Product(tId: productID, paId: 0, title: account.productTitle,
                            imgUrl: "", price: 0, currentPrice: 0, sellType: sellType,
                            startAtMs: account.productStartAt, startRaw: "",
                            taskCount: -1, remainCount: -1, isRemain: true)
            if p.startAtMs - DXConfig.earlyMs <= DXClock.shared.nowServerMs() + 200 {
                runNow(accountID: accountID)
            } else if schedule(accountID: accountID, product: p) {
                return .scheduled
            } else {
                return .blocked("无法定时：该账号已有 2 个定时任务或该时刻已定时")
            }
            return .scheduled
        case .restricted:
            DXStore.shared.log(name, "无法定时：该账号看不到商品「\(account.displayProduct)」（站点限制，看不到也抢不了），请从该账号的商品列表重选")
            return .blocked("该账号看不到此商品（站点受限），无法定时")
        case .invalidSession:
            DXStore.shared.log(name, "无法定时：登录已过期，请重新登录")
            return .blocked("登录已过期，请重新登陆")
        case .unknown:
            DXStore.shared.log(name, "无法定时：无法确认该账号能否看到此商品（网络异常），请稍后重试")
            return .blocked("检测失败：网络异常，请稍后重试")
        }
    }

    func runNow(accountID: UUID) {
        guard var account = DXStore.shared.account(accountID) else { return }
        if let limit = DXStore.shared.grabLimit(accountID: accountID) {
            DXStore.shared.log(DXStore.shared.displayName(account),
                               "⛔ 无法运行：\(limitBlockNote(limit))")
            return
        }
        guard !account.productId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DXStore.shared.log(DXStore.shared.displayName(account), "无法运行：商品 ID 为空")
            return
        }
        guard let session = DXConfig.extractSessionValue(account.session) else {
            DXStore.shared.log(DXStore.shared.displayName(account), "无法运行：Cookie 格式不正确，需要 PHPSESSID 值")
            return
        }
        guard !runningAccountIDs.contains(accountID) else { return }
        cancelJob(accountID: accountID, silent: true)
        account.session = session
        account.state = .running
        account.targetServerAt = 0
        DXStore.shared.updateAccount(account)
        runningAccountIDs.insert(accountID)
        let name = DXStore.shared.displayName(account)
        DXStore.shared.log(name, "立即开始抢购：商品 \(account.productId) · \(account.productTitle)")
        syncKeepAlive()
        launchEngine(accountID: accountID, session: session, name: name, productID: account.productId)
    }

    func stop(accountID: UUID) {
        cancelJob(accountID: accountID)
        DXGrabEngine.cancel(accountID: accountID)
        guard var account = DXStore.shared.account(accountID) else { return }
        let name = DXStore.shared.displayName(account)
        let wasRunning = runningAccountIDs.contains(accountID)
        runningAccountIDs.remove(accountID)
        engineTasks[accountID]?.cancel()
        engineTasks.removeValue(forKey: accountID)
        if wasRunning || account.state == .running {
            account.state = .stopped
            account.targetServerAt = 0
            DXStore.shared.updateAccount(account)
            DXStore.shared.log(name, "已手动停止该账号")
            DXNotifications.shared.notifyResult(accountID: accountID, accountName: name, result: .cancelled)
        }
        syncKeepAlive()
    }

    /// 取消某账号全部定时（手机「停止」/ 删除账号 / 授权失效等）
    func cancelJob(accountID: UUID, silent: Bool = false) {
        let jobs = DXStore.shared.jobs(for: accountID)
        for job in jobs {
            cancelWaitTask(job)
            DXNotifications.shared.cancelBackup(job)
        }
        DXNotifications.shared.cancelBackup(accountID: accountID)
        DXStore.shared.removeJobs(for: accountID)
        if var account = DXStore.shared.account(accountID),
           account.state == .scheduled || account.state == .waiting {
            account.state = .stopped
            account.targetServerAt = 0
            DXStore.shared.updateAccount(account)
            if !jobs.isEmpty && !silent {
                DXStore.shared.log(DXStore.shared.displayName(account), "已取消定时（\(jobs.count) 个）")
            }
        }
        syncKeepAlive()
    }

    /// 取消单条定时（同一账号的其他定时继续保留并按顺序执行）
    func cancelJob(_ job: ScheduledJob, silent: Bool = false) {
        cancelWaitTask(job)
        DXNotifications.shared.cancelBackup(job)
        DXStore.shared.removeJob(job)
        if var account = DXStore.shared.account(job.accountID) {
            let remaining = DXStore.shared.jobs(for: job.accountID)
            if let next = remaining.first, account.state != .running {
                account.state = .scheduled
                account.targetServerAt = next.targetServerAt
                DXStore.shared.updateAccount(account)
            } else if remaining.isEmpty,
                      account.state == .scheduled || account.state == .waiting {
                account.state = .stopped
                account.targetServerAt = 0
                DXStore.shared.updateAccount(account)
                if !silent {
                    DXStore.shared.log(DXStore.shared.displayName(account),
                                       "已取消定时：\(DXConfig.formatClock(job.targetServerAt)) 开抢")
                }
            }
        }
        syncKeepAlive()
    }

    /// 用户手动「全部取消定时」：取消所有账号等待中的定时任务（含关键词自动定时）
    func cancelAllJobs() {
        let ids = Set(DXStore.shared.jobs.map { $0.accountID })
        guard !ids.isEmpty else { return }
        for id in ids { cancelJob(accountID: id) }
        DXStore.shared.logSystem("定时", "已取消全部定时任务（\(ids.count) 个账号）")
        syncKeepAlive()
    }

    /// 用户手动「取消勾选账号的定时」：逐个取消选中账号的全部等待定时任务
    func cancelJobs(accountIDs: Set<UUID>) {
        guard !accountIDs.isEmpty else { return }
        for id in accountIDs where !DXStore.shared.jobs(for: id).isEmpty {
            cancelJob(accountID: id)
        }
        syncKeepAlive()
    }

    private func cancelWaitTask(_ job: ScheduledJob) {
        waitTasks[job.id]?.cancel()
        waitTasks.removeValue(forKey: job.id)
        waitingJobIDs.remove(job.id)
    }

    // MARK: - 定时等待流程

    private func startWaitTask(_ job: ScheduledJob) {
        waitTasks[job.id]?.cancel()
        waitingJobIDs.insert(job.id)
        // 隧道接管期间不在主 App 进程内重复等待（扩展进程会执行同一条定时）
        if DXTunnelMode.isTakeover {
            waitTasks.removeValue(forKey: job.id)
            return
        }
        waitTasks[job.id] = Task { [weak self] in
            await self?.waitForJob(job)
        }
    }

    private func waitForJob(_ job: ScheduledJob) async {
        let target = job.targetServerAt
        let name = job.label
        let stillExists: () -> Bool = { DXStore.shared.job(id: job.id) != nil }

        // 提前 5 分钟重新校准服务器时钟
        let preWake = target - DXConfig.preWakeMs
        if DXClock.shared.nowServerMs() < preWake {
            await sleepUntilServerMs(preWake)
            guard !Task.isCancelled, stillExists() else { return }
        }
        do {
            let offset = try await DXAPI.fetchServerOffset()
            guard !Task.isCancelled, stillExists() else { return }
            let old = DXClock.shared.offset
            DXClock.shared.forceUpdate(offset)
            DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时前时间校准：时钟偏移修正 \(offset - old >= 0 ? "+" : "")\(offset - old) 毫秒，进入准点等待")
        } catch {
            DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时前时间校准失败（\(error.localizedDescription)），沿用当前时钟继续等待到点")
        }

        // 开抢前 8 秒复验 Cookie，失效则提前取消并通知
        let recheckAt = target - DXConfig.recheckLeadMs
        if DXClock.shared.nowServerMs() < recheckAt {
            await sleepUntilServerMs(recheckAt)
            guard !Task.isCancelled, stillExists() else { return }
        }
        if DXClock.shared.nowServerMs() < target - 1000 {
            if let acc = DXStore.shared.account(job.accountID), let session = DXConfig.extractSessionValue(acc.session) {
                let state = await DXAPI.checkSession(session)
                if state == .invalid {
                    if let refreshed = await autoRelogin(accountID: job.accountID), !refreshed.isEmpty {
                        DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时前 Cookie 已过期，已自动重登并继续等待")
                    } else {
                        cancelJob(accountID: job.accountID, silent: true)
                        if var a = DXStore.shared.account(job.accountID) {
                            a.state = .sessionInvalid
                            a.targetServerAt = 0
                            DXStore.shared.updateAccount(a)
                        }
                        DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时前校验 Cookie：登录已过期，已提前取消该定时")
                        DXNotifications.shared.notifyResult(accountID: job.accountID, accountName: name, result: .sessionInvalid)
                        return
                    }
                }
            }
        }

        await sleepUntilServerMs(target)
        guard !Task.isCancelled, stillExists() else { return }

        // 同一账号前一个抢购仍在进行（时长 8 秒）：排队等它结束再启动下一条定时
        var queuedWaitMs: Int64 = 0
        if runningAccountIDs.contains(job.accountID) {
            let waitStart = DXClock.shared.nowServerMs()
            while runningAccountIDs.contains(job.accountID) && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, stillExists() else { return }
            queuedWaitMs = max(0, DXClock.shared.nowServerMs() - waitStart)
            if queuedWaitMs > 0 {
                DXStore.shared.log(name, "⏳ 前一个抢购进行中，排队等待约 \(queuedWaitMs / 1000) 秒后启动定时 \(DXConfig.formatClock(target))")
            }
        }

        let now = DXClock.shared.nowServerMs()
        let graceViolation = queuedWaitMs == 0 ? now > target + DXConfig.lateGraceMs : now > job.startServerAt + DXConfig.catchUpWindowMs
        if graceViolation {
            let lateSec = max(1, (now - target) / 1000)
            let msg = "定时 \(DXConfig.formatClock(target)) 启动失败：系统延迟约 \(lateSec) 秒（超过允许宽限），已放弃本次抢购"
            cancelJob(job, silent: true)
            if var a = DXStore.shared.account(job.accountID), DXStore.shared.jobs(for: job.accountID).isEmpty {
                a.state = .failed
                a.targetServerAt = 0
                a.statusNote = msg
                DXStore.shared.updateAccount(a)
            }
            DXStore.shared.log(name, "\(DXClock.shared.stamp()) " + msg)
            DXNotifications.shared.notifyResult(accountID: job.accountID, accountName: name, result: .error(msg))
            return
        }

        cancelJob(job, silent: true)
        guard var account = DXStore.shared.account(job.accountID) else { return }
        guard let session = DXConfig.extractSessionValue(account.session) else {
            account.state = .sessionInvalid
            account.targetServerAt = DXStore.shared.jobs(for: job.accountID).first?.targetServerAt ?? 0
            DXStore.shared.updateAccount(account)
            DXNotifications.shared.notifyResult(accountID: job.accountID, accountName: name, result: .sessionInvalid)
            return
        }
        account.state = .running
        account.targetServerAt = 0
        DXStore.shared.updateAccount(account)
        runningAccountIDs.insert(job.accountID)
        let lag = now - target
        DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时 \(DXConfig.formatClock(target)) 已到（提前 \(DXConfig.earlySec) 秒）开始抢购 · 启动偏差 \(lag >= 0 ? "+" : "")\(lag) 毫秒" + (queuedWaitMs > 0 ? " · 队列等待 \(queuedWaitMs / 1000) 秒" : ""))
        syncKeepAlive()
        launchEngine(accountID: job.accountID, session: session, name: name, productID: job.productID, startAtMs: job.startServerAt)
    }

    /// 准点等待：先用可取消的 Task.sleep 粗睡到目标前 1.5 秒，再把剩余时间映射到单调时钟，
    /// 在独立高优先级线程内微睡 + 自旋，把启动误差压到约 1 毫秒（对齐安卓 waitUntil 的做法）。
    private func sleepUntilServerMs(_ target: Int64) async {
        let remaining = target - DXClock.shared.nowServerMs()
        guard remaining > 0 else { return }
        if remaining > 1500 {
            let coarseNs = UInt64(remaining - 1350) * 1_000_000
            try? await Task.sleep(nanoseconds: coarseNs)
        }
        guard !Task.isCancelled else { return }
        let left = target - DXClock.shared.nowServerMs()
        guard left > 0 else { return }
        // 换算一次单调时钟截止点，之后完全不受系统墙钟调整影响
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(left) * 1_000_000
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now >= deadline { break }
                    let gap = deadline - now
                    if gap > 20_000_000 {
                        usleep(2000)
                    } else if gap > 4_000_000 {
                        usleep(300)
                    } else if gap > 400_000 {
                        usleep(40)
                    }
                    // 最后 0.4 毫秒纯自旋
                }
                continuation.resume()
            }
        }
    }

    // MARK: - 抢购执行与结果

    private func launchEngine(accountID: UUID, session: String, name: String, productID: String, startAtMs: Int64 = 0, retry: Bool = false) {
        engineTasks[accountID] = Task { [weak self] in
            guard let self = self else { return }
            let result = await DXGrabEngine.run(
                accountID: accountID,
                productID: productID,
                session: session,
                accountName: name,
                durationSec: DXConfig.durationSec,
                startAtMs: startAtMs,
                log: { line in
                    #if TUNNEL_EXTENSION
                    Task { @DXEngineActor in DXStore.shared.log(name, line) }
                    #else
                    Task { @MainActor in DXStore.shared.log(name, line) }
                    #endif
                }
            )
            if Task.isCancelled { return }

            // 会话失效且保存了账号密码：自动重登并重试一轮（对齐安卓 v2.16.0）
            if case .sessionInvalid = result, !retry,
               let account = DXStore.shared.account(accountID), account.hasPassword {
                if let fresh = await self.autoRelogin(accountID: accountID) {
                    DXStore.shared.log(name, "\(DXClock.shared.stamp()) 自动重登后重试结束")
                    self.launchEngine(accountID: accountID, session: fresh, name: name, productID: productID, retry: true)
                    return
                }
            }

            if case .accountLimit(let limit) = result {
                // 记录限制日期：到期前账号不参与任何抢购 / 定时 / 自动定时
                DXStore.shared.setGrabLimit(accountID: accountID, limit)
                DXStore.shared.log(name, "⛔ \(limit.message)（\(limit.untilDateText) 前不参与抢购活动）")
            }

            if var account = DXStore.shared.account(accountID) {
                account.state = self.state(for: result)
                switch result {
                case .success(let title, _): account.statusNote = "抢到了：\(title)"
                case .orderUnknown(let msg): account.statusNote = msg
                case .stopKeyword(let kw): account.statusNote = "命中「\(kw)」"
                case .soldOut(let msg): account.statusNote = msg.isEmpty ? "未抢到：任务抢光了，下次再来吧" : msg
                case .error(let msg): account.statusNote = msg
                case .accountLimit(let limit): account.statusNote = limit.message
                default: account.statusNote = ""
                }
                DXStore.shared.updateAccount(account)
            }
            let imageURL: String
            if case .success(_, let img) = result { imageURL = img } else { imageURL = "" }
            DXNotifications.shared.notifyResult(accountID: accountID, accountName: name, result: result, imageURL: imageURL)
            self.runningAccountIDs.remove(accountID)
            self.engineTasks.removeValue(forKey: accountID)
            // 同一账号还有下一条定时在排队：把状态切回定时中，保持卡片显示正确
            if let next = DXStore.shared.jobs(for: accountID).first,
               var acc = DXStore.shared.account(accountID) {
                acc.state = .scheduled
                acc.targetServerAt = next.targetServerAt
                DXStore.shared.updateAccount(acc)
            }
            self.syncKeepAlive()
        }
    }

    private func state(for result: GrabResult) -> AccountState {
        switch result {
        case .success: return .success
        case .orderUnknown: return .orderUnknown
        case .sessionInvalid: return .sessionInvalid
        case .stopKeyword: return .stopKeyword
        case .soldOut: return .timeout
        case .timeout: return .timeout
        case .cancelled: return .stopped
        case .error: return .failed
        case .accountLimit: return .limited
        }
    }

    /// 用已保存手机号 / 密码自动重登，写回 Cookie 与 H5 userJson
    @discardableResult
    private func autoRelogin(accountID: UUID) async -> String? {
        guard var account = DXStore.shared.account(accountID), account.hasPassword else { return nil }
        let res = await DXAPI.login(phone: account.phone, password: account.password)
        guard res.ok, !res.session.isEmpty else {
            DXStore.shared.log(DXStore.shared.displayName(account), "自动重登失败：\(res.message)")
            return nil
        }
        account.session = res.session
        if !res.userJson.isEmpty { account.userJson = res.userJson }
        if account.name.isEmpty && !res.username.isEmpty { account.name = res.username }
        DXStore.shared.updateAccount(account)
        DXStore.shared.log(DXStore.shared.displayName(account), "\(DXClock.shared.stamp()) Cookie 已过期，已自动重新登录（ID \(res.userID)）")
        return res.session
    }

    // MARK: - 保活开关

    func setKeepAliveEnabled(_ enabled: Bool) {
        DXStore.shared.keepAliveEnabled = enabled
        DXStore.shared.save()
        syncKeepAlive()
    }

    func syncKeepAlive() {
        if DXTunnelMode.isTakeover {
            // 隧道接管：由 VPN 扩展常驻执行，主 App 不再需要音频 / 定位 / 后台刷新保活
            if keepAliveActive {
                DXKeepAlive.shared.stop()
                keepAliveActive = false
            }
            return
        }
        // 保活始终跟随「有定时任务 / 正在抢购 / 关键词提醒开启且有关键词」，
        // 不依赖历史版本保存的开关值，避免旧数据把它关掉；关键词提醒要每半小时后台检测，也需要保活。
        DXStore.shared.keepAliveEnabled = true
        let alert = DXStore.shared.alertSettings
        let alertNeeded = alert.enabled && !alert.cleanedKeywords.isEmpty
        // 石榴模块的任务 / 定时同样需要保活
        let slNeeded = !SLStore.shared.grabTasks.isEmpty
            || !SLStore.shared.trialJobs.isEmpty
            || !SLScheduler.shared.runningActivityIDs.isEmpty
            || !SLScheduler.shared.applyingProductIDs.isEmpty
        let channelEnabled = DXStore.shared.audioKeepAliveEnabled || DXStore.shared.locationKeepAliveEnabled
        let needed = (!DXStore.shared.jobs.isEmpty || !runningAccountIDs.isEmpty || alertNeeded || slNeeded)
            && DXStore.shared.keepAliveUserEnabled && channelEnabled
        if needed {
            if !keepAliveActive { DXKeepAlive.shared.start(); keepAliveActive = true }
            else { DXKeepAlive.shared.ensureRunning() }
        } else {
            if keepAliveActive { DXKeepAlive.shared.stop(); keepAliveActive = false }
        }
        DXBackgroundRefresh.shared.scheduleIfNeeded()
    }

    /// 进后台 / 回前台时补一次保活确认，并把状态写进日志便于排查
    func ensureKeepAliveRunning() {
        guard keepAliveActive, !DXTunnelMode.isTakeover else { return }
        DXKeepAlive.shared.ensureRunning()
    }

    // MARK: - 隧道接管 / 扩展进程同步

    /// 隧道接管状态变化（主 App）：重新登记本地等待任务；接管时只登记不创建等待 Task，解除接管后恢复本地定时
    func tunnelModeChanged() {
        for (_, task) in waitTasks { task.cancel() }
        waitTasks.removeAll()
        waitingJobIDs.removeAll()
        bootstrapped = false
        bootstrap()
    }

    /// 扩展进程 / 主 App 每秒调用：把共享状态里的定时任务与当前等待 Task 对齐（新增 / 取消 / 补抢 / 过点清理）
    func reconcileWithStore() {
        let store = DXStore.shared
        let jobs = store.jobs
        let ids = Set(jobs.map { $0.id })
        if DXTunnelMode.isTakeover {
            // 主 App 接管期间：只同步等待集合供界面显示计数，不创建本地等待任务
            for (_, task) in waitTasks { task.cancel() }
            waitTasks.removeAll()
            if waitingJobIDs != ids { waitingJobIDs = ids }
            return
        }
        for (id, task) in waitTasks where !ids.contains(id) {
            task.cancel()
            waitTasks.removeValue(forKey: id)
            waitingJobIDs.remove(id)
        }
        for id in waitingJobIDs where !ids.contains(id) {
            waitingJobIDs.remove(id)
        }
        let now = DXClock.shared.nowServerMs()
        for job in jobs where waitTasks[job.id] == nil {
            if job.targetServerAt >= now - DXConfig.lateGraceMs {
                startWaitTask(job)
            } else if now <= job.startServerAt + DXConfig.catchUpWindowMs {
                _ = tryCatchUp(job, reason: "隧道同步补抢")
            } else {
                cancelJob(job, silent: true)
                if var a = store.account(job.accountID), store.jobs(for: job.accountID).isEmpty {
                    a.state = .stopped
                    a.targetServerAt = 0
                    a.statusNote = "未执行：应用与隧道均未运行"
                    store.updateAccount(a)
                }
                store.log(store.account(job.accountID).map { store.displayName($0) } ?? "账号",
                          "定时 \(DXConfig.formatClock(job.targetServerAt)) 未能启动（已过宽限），已复位")
            }
        }
    }
}

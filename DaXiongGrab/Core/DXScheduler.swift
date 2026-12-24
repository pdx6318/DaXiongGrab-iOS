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
/// 开抢前 3 秒启动、提前 5 分钟重校时钟、开抢前 8 秒复验 Cookie、迟到 1 秒放弃、静音音频保活。
@MainActor
@Observable
final class DXScheduler {
    static let shared = DXScheduler()

    var runningAccountIDs: Set<UUID> = []
    var waitingAccountIDs: Set<UUID> = []
    var keepAliveActive: Bool = false

    private var waitTasks: [UUID: Task<Void, Never>] = [:]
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
        let nowWaiting = Array(waitTasks.keys)
        for id in nowWaiting {
            waitTasks[id]?.cancel()
            waitTasks.removeValue(forKey: id)
            DXNotifications.shared.cancelBackup(accountID: id)
        }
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
        for job in DXStore.shared.jobs {
            DXStore.shared.removeJob(job.accountID)
            if var acc = DXStore.shared.account(job.accountID),
               acc.state == .scheduled || acc.state == .waiting || acc.state == .running {
                acc.state = .stopped
                acc.targetServerAt = 0
                DXStore.shared.updateAccount(acc)
            }
            touched = true
        }
        for id in Array(runningAccountIDs) {
            if var acc = DXStore.shared.account(id), acc.state == .running {
                acc.state = .stopped
                acc.targetServerAt = 0
                DXStore.shared.updateAccount(acc)
                touched = true
            }
        }
        runningAccountIDs.removeAll()
        waitingAccountIDs.removeAll()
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
        for job in DXStore.shared.jobs {
            guard var account = DXStore.shared.account(job.accountID) else {
                DXStore.shared.removeJob(job.accountID)
                continue
            }
            if let limit = DXStore.shared.grabLimit(accountID: job.accountID) {
                DXStore.shared.removeJob(job.accountID)
                account.state = .limited
                account.targetServerAt = 0
                account.statusNote = limit.message
                DXStore.shared.updateAccount(account)
                DXStore.shared.log(DXStore.shared.displayName(account),
                                   "⛔ 账号近30天抢购已达上限，已取消其定时任务（\(limit.untilDateText) 前不参与抢购）")
                continue
            }
            if job.targetServerAt < now - DXConfig.lateGraceMs {
                DXStore.shared.removeJob(job.accountID)
                account.state = .stopped
                account.targetServerAt = 0
                DXStore.shared.updateAccount(account)
                DXStore.shared.log(DXStore.shared.displayName(account),
                                   "定时 \(DXConfig.formatClock(job.targetServerAt)) 未能启动（应用未运行或超过 1 秒宽限），已复位")
                continue
            }
            account.state = .scheduled
            account.targetServerAt = job.targetServerAt
            DXStore.shared.updateAccount(account)
            waitingAccountIDs.insert(job.accountID)
            startWaitTask(job)
        }
    }

    // MARK: - 定时 / 立即运行 / 停止

    private func limitBlockNote(_ limit: DXGrabLimit) -> String {
        "该账号近30天抢购已达上限，\(limit.untilDateText) 前不参与抢购/定时"
    }

    /// 从 0元购预告列表点选商品后定时（开抢前 3 秒）
    func schedule(accountID: UUID, product: Product) {
        guard var account = DXStore.shared.account(accountID) else { return }
        if let limit = DXStore.shared.grabLimit(accountID: accountID) {
            DXStore.shared.log(DXStore.shared.displayName(account),
                               "⛔ 无法定时：\(limitBlockNote(limit))")
            return
        }
        guard account.hasSession else {
            DXStore.shared.log(DXStore.shared.displayName(account), "无法定时：尚未登录，请先点击「登录」获取 Cookie")
            return
        }
        guard product.startAtMs > 0 else {
            DXStore.shared.log(DXStore.shared.displayName(account), "无法定时：商品缺少开抢时间")
            return
        }
        let target = product.startAtMs - DXConfig.earlyMs
        account.productId = product.tId
        account.productTitle = product.title
        account.productStartAt = product.startAtMs
        DXStore.shared.updateAccount(account)

        if target <= DXClock.shared.nowServerMs() + 200 {
            runNow(accountID: accountID)
            return
        }
        cancelJob(accountID: accountID, silent: true)
        let job = ScheduledJob(accountID: accountID,
                               label: DXStore.shared.displayName(account),
                               productID: product.tId,
                               productTitle: product.title,
                               targetServerAt: target,
                               durationSec: DXConfig.durationSec,
                               createdAt: Date())
        DXStore.shared.setJob(job)
        account.state = .scheduled
        account.targetServerAt = target
        DXStore.shared.updateAccount(account)
        waitingAccountIDs.insert(accountID)
        DXNotifications.shared.scheduleBackup(for: job, accountName: job.label)
        DXStore.shared.log(job.label, "已为 \(job.label) 定时：\(DXConfig.formatClock(product.startAtMs)) 开抢（提前 3 秒，\(DXConfig.formatClock(target)) 启动）")
        startWaitTask(job)
        syncKeepAlive()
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
            } else {
                schedule(accountID: accountID, product: p)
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

    func cancelJob(accountID: UUID, silent: Bool = false) {
        waitTasks[accountID]?.cancel()
        waitTasks.removeValue(forKey: accountID)
        waitingAccountIDs.remove(accountID)
        DXNotifications.shared.cancelBackup(accountID: accountID)
        let hadJob = DXStore.shared.job(for: accountID) != nil
        DXStore.shared.removeJob(accountID)
        if var account = DXStore.shared.account(accountID),
           account.state == .scheduled || account.state == .waiting {
            account.state = .stopped
            account.targetServerAt = 0
            DXStore.shared.updateAccount(account)
            if hadJob && !silent {
                DXStore.shared.log(DXStore.shared.displayName(account), "已取消定时")
            }
        }
        syncKeepAlive()
    }

    // MARK: - 定时等待流程

    private func startWaitTask(_ job: ScheduledJob) {
        waitTasks[job.accountID]?.cancel()
        waitTasks[job.accountID] = Task { [weak self] in
            await self?.waitForJob(job)
        }
    }

    private func waitForJob(_ job: ScheduledJob) async {
        let target = job.targetServerAt
        let name = job.label

        // 提前 5 分钟重新校准服务器时钟
        let preWake = target - DXConfig.preWakeMs
        if DXClock.shared.nowServerMs() < preWake {
            await sleepUntilServerMs(preWake)
            guard !Task.isCancelled, DXStore.shared.job(for: job.accountID) != nil else { return }
        }
        do {
            let offset = try await DXAPI.fetchServerOffset()
            guard !Task.isCancelled, DXStore.shared.job(for: job.accountID) != nil else { return }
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
            guard !Task.isCancelled, DXStore.shared.job(for: job.accountID) != nil else { return }
        }
        if DXClock.shared.nowServerMs() < target - 1000 {
            if let acc = DXStore.shared.account(job.accountID), let session = DXConfig.extractSessionValue(acc.session) {
                let state = await DXAPI.checkSession(session)
                if state == .invalid {
                    if let refreshed = await autoRelogin(accountID: job.accountID), !refreshed.isEmpty {
                        DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时前 Cookie 已过期，已自动重登并继续等待")
                    } else {
                        cancelJob(accountID: job.accountID)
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
        guard !Task.isCancelled, DXStore.shared.job(for: job.accountID) != nil else { return }

        let now = DXClock.shared.nowServerMs()
        if now > target + DXConfig.lateGraceMs {
            let lateSec = max(1, (now - target) / 1000)
            let msg = "定时 \(DXConfig.formatClock(target)) 启动失败：系统延迟约 \(lateSec) 秒（超过 \(DXConfig.lateGraceMs / 1000) 秒宽限），已放弃本次抢购"
            cancelJob(accountID: job.accountID, silent: true)
            if var a = DXStore.shared.account(job.accountID) {
                a.state = .failed
                a.targetServerAt = 0
                a.statusNote = msg
                DXStore.shared.updateAccount(a)
            }
            DXStore.shared.log(name, "\(DXClock.shared.stamp()) " + msg)
            DXNotifications.shared.notifyResult(accountID: job.accountID, accountName: name, result: .error(msg))
            return
        }

        cancelJob(accountID: job.accountID, silent: true)
        guard var account = DXStore.shared.account(job.accountID) else { return }
        guard let session = DXConfig.extractSessionValue(account.session) else {
            account.state = .sessionInvalid
            DXStore.shared.updateAccount(account)
            DXNotifications.shared.notifyResult(accountID: job.accountID, accountName: name, result: .sessionInvalid)
            return
        }
        account.state = .running
        account.targetServerAt = 0
        DXStore.shared.updateAccount(account)
        runningAccountIDs.insert(job.accountID)
        let lag = now - target
        DXStore.shared.log(name, "\(DXClock.shared.stamp()) 定时 \(DXConfig.formatClock(target)) 已到（提前 3 秒）开始抢购 · 启动偏差 \(lag >= 0 ? "+" : "")\(lag) 毫秒")
        syncKeepAlive()
        launchEngine(accountID: job.accountID, session: session, name: name, productID: job.productID)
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

    private func launchEngine(accountID: UUID, session: String, name: String, productID: String, retry: Bool = false) {
        engineTasks[accountID] = Task { [weak self] in
            guard let self = self else { return }
            let result = await DXGrabEngine.run(
                accountID: accountID,
                productID: productID,
                session: session,
                accountName: name,
                durationSec: DXConfig.durationSec,
                log: { line in
                    Task { @MainActor in DXStore.shared.log(name, line) }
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
        let needed = !DXStore.shared.jobs.isEmpty || !runningAccountIDs.isEmpty || alertNeeded || slNeeded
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
        guard keepAliveActive else { return }
        DXKeepAlive.shared.ensureRunning()
    }
}

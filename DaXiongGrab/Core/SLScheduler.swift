import Foundation
import SwiftUI

/// 预热试探结果（同一 MainActor 上读写：预热任务与准点抢购都跑在主线程协作调度）
final class SLPrewarmBox {
    var done = false
    var success = false
    var orderId = ""
    var brief = ""
    /// 预热触发冷却后估算的冷却结束时刻（单调时钟纳秒）；0 表示未触发冷却
    var cooldownUntilNs: UInt64 = 0
}

/// 石榴模块调度中心：0元抢购预约（预热 9 秒 / 提前 13 秒唤醒 / 冷却重试 / 迟到宽限 3 秒）、
/// 立即抢购、试用申请与定时重试（0:01 / X:01）、待提交订单巡检（8:25–21:25 每小时 25 分）、自动重登。
/// 所有时间统一使用服务器时钟域（DXClock）；等待使用单调时钟，保证准点。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class SLScheduler {
    static let shared = SLScheduler()

    /// 正在执行 0 元抢购（含立即抢购）的商品
    var runningActivityIDs: Set<Int64> = []
    /// 正在等待到点的 0 元抢购预约
    var waitingGrabIDs: Set<Int64> = []
    /// 正在批量申请试用的商品
    var applyingProductIDs: Set<Int64> = []

    private var grabWaitTasks: [Int64: Task<Void, Never>] = [:]
    private var trialWaitTasks: [Int64: Task<Void, Never>] = [:]
    private var orderCheckTask: Task<Void, Never>?
    private var bootstrapped = false

    // MARK: - 生命周期

    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        restoreGrabTasks()
        restoreTrialJobs()
        startOrderCheckLoop()
        syncKeepAlive()
    }

    func syncKeepAlive() {
        DXScheduler.shared.syncKeepAlive()
    }

    /// 试用定时申请的下一次触发时刻：尊重用户在栏目右上角设置的固定时间，未设置时沿用接口提示
    private func retryAt(msg: String, now: Int64) -> Int64 {
        let st = SLStore.shared
        return SLConfig.resolveRetryAt(
            msg: msg,
            now: now,
            customHour: st.trialApplyCustom ? st.trialApplyHour : nil,
            customMinute: st.trialApplyCustom ? st.trialApplyMinute : nil,
            customSecond: st.trialApplyCustom ? st.trialApplySecond : nil
        )
    }

    /// 授权失效（到期 / 停用 / 作废）时由授权闸门调用：停止全部 0 元抢购预约、试用定时与待提交订单巡检
    func cancelAllForLicenseLock() {
        let store = SLStore.shared
        var touched = false
        for (id, task) in grabWaitTasks {
            task.cancel()
            SLNotifications.shared.cancelGrabBackup(activityId: id)
        }
        grabWaitTasks.removeAll()
        waitingGrabIDs.removeAll()
        for task in store.grabTasks {
            SLNotifications.shared.cancelGrabBackup(activityId: task.activityId)
            store.removeGrabTask(task.activityId)
            touched = true
        }
        for (_, task) in trialWaitTasks {
            task.cancel()
        }
        trialWaitTasks.removeAll()
        for job in store.trialJobs {
            store.removeTrialJob(job.activityId)
            touched = true
        }
        orderCheckTask?.cancel()
        orderCheckTask = nil
        // 允许重新激活后再次 bootstrap
        bootstrapped = false
        if touched {
            store.log("系统", "⛔ 授权已失效，已停止全部石榴抢购 / 试用定时任务")
        }
        syncKeepAlive()
    }

    private func restoreGrabTasks() {
        if DXTunnelMode.isTakeover { return }
        let store = SLStore.shared
        let now = DXClock.nowServerMs()
        for task in store.grabTasks {
            if task.targetAt < now - SLConfig.lateGraceMs {
                store.removeGrabTask(task.activityId)
                SLNotifications.shared.cancelGrabBackup(activityId: task.activityId)
                let msg = "0元抢购「\(task.displayTitle)」未能启动：已过点（应用未运行或超过 \(SLConfig.lateGraceMs / 1000) 秒宽限），已放弃本次抢购"
                store.log("抢购", "⚠ \(msg)")
                SLNotifications.shared.notifyText(title: "0元抢购未执行", body: msg)
                continue
            }
            startGrabWaitTask(task)
        }
    }

    private func restoreTrialJobs() {
        if DXTunnelMode.isTakeover { return }
        let store = SLStore.shared
        let now = DXClock.nowServerMs()
        let snapshot = store.trialJobs
        for job in snapshot {
            if job.targetAt <= now {
                if now - job.targetAt <= 5 * 60_000 {
                    // 刚过点（应用刚启动）：立即补跑一次
                    trialWaitTasks[job.activityId]?.cancel()
                    trialWaitTasks[job.activityId] = Task { [weak self] in
                        await self?.runTrialJob(activityId: job.activityId)
                    }
                } else if let idx = store.trialJobs.firstIndex(where: { $0.activityId == job.activityId }) {
                    // 长时间错过：顺延到下一个站点要求的整点，避免在错误时段空跑
                    let nt = retryAt(msg: job.lastMsg.isEmpty ? "请0点再来" : job.lastMsg, now: now)
                    store.trialJobs[idx].targetAt = nt
                    store.save()
                    store.log("石榴", "⏰ 「\(job.displayTitle)」定时 \(SLConfig.fullDateTime(job.targetAt)) 因应用未运行错过，已顺延到 \(SLConfig.fullDateTime(nt))")
                    if let updated = store.trialJob(job.activityId) { startTrialWaitTask(job: updated) }
                }
            } else {
                startTrialWaitTask(job: job)
            }
        }
    }

    // MARK: - 账号辅助

    func namesOf(_ ids: [UUID]) -> String {
        let store = SLStore.shared
        let names = ids.compactMap { store.account($0) }.map { store.displayName($0) }
        return names.isEmpty ? "全部账号（旧版预约）" : names.joined(separator: "、")
    }

    /// 用已保存手机号 / 密码自动重登，写回 Cookie 与账号ID
    private func relogin(accountID: UUID) async -> SLAccount? {
        let store = SLStore.shared
        guard let acc = store.account(accountID), acc.hasPassword else { return nil }
        let name = store.displayName(acc)
        let lr = await SLAPI.login(phone: acc.phone, password: acc.password)
        guard lr.ok, !lr.session.isEmpty else {
            store.log(name, "✗ 自动重新登录失败：\(lr.message)")
            return nil
        }
        store.applyRelogin(accountID: accountID, session: lr.session, userId: lr.userId, username: lr.username)
        store.log(name, "↻ 自动重新登录成功（ID \(lr.userId)）")
        return store.account(accountID)
    }

    // MARK: - 0元抢购：预约 / 取消 / 立即抢购

    /// 计算并保存一条 0 元抢购预约。成功返回提示文案，失败（时间已过/无可用账号）返回 nil
    @discardableResult
    func reserveGrab(product: SLZeroProduct, detail: SLActivityDetail, offsetSec: Int, accountIDs: [UUID]) -> String? {
        let store = SLStore.shared
        let now = DXClock.nowServerMs()
        let target = SLConfig.computeTarget(detail: detail, offsetSec: offsetSec, fallbackNow: now)
        guard target > now + 500 else { return nil }
        let ids = accountIDs.filter { id in store.accounts.contains { $0.id == id && $0.isReady } }
        guard !ids.isEmpty else { return nil }
        let title = product.displayTitle
        let img = detail.img.isEmpty ? product.img : detail.img
        let pf = detail.platform.isEmpty ? product.platform : detail.platform
        let price = detail.rPayment.trimmingCharacters(in: .whitespaces).isEmpty ? product.rPayment : detail.rPayment
        let task = SLGrabTask(activityId: product.id, title: title, img: img, platform: pf, price: price,
                              targetAt: target, offsetSec: offsetSec, accountIDs: ids,
                              createdAt: Int64(Date().timeIntervalSince1970 * 1000))
        store.upsertGrabTask(task)
        if detail.countDown > 0 {
            store.setNext(id: product.id, nextAt: SLConfig.releaseBoundary(detail: detail, fallbackNow: now))
        }
        let names = namesOf(ids)
        SLNotifications.shared.scheduleGrabBackup(for: task, names: names)
        store.log("预约", "⚡ 已预约 0 元抢购：「\(title)」\(SLConfig.fullDateTime(target)) 发起（整点后 \(offsetSec) 秒，参与账号：\(names)）")
        startGrabWaitTask(task)
        syncKeepAlive()
        return "已预约：\(SLConfig.fullDateTime(target)) 发起抢购（整点后 \(offsetSec) 秒）"
    }

    func cancelGrab(_ activityId: Int64) {
        let store = SLStore.shared
        guard let task = store.grabTask(activityId) else { return }
        grabWaitTasks[activityId]?.cancel()
        grabWaitTasks.removeValue(forKey: activityId)
        waitingGrabIDs.remove(activityId)
        store.removeGrabTask(activityId)
        SLNotifications.shared.cancelGrabBackup(activityId: activityId)
        store.log("抢购", "已取消 0 元抢购预约：「\(task.displayTitle)」")
        syncKeepAlive()
    }

    /// 账号被删除后清理已清空的任务（由 SLStore.deleteAccount 调用）
    func cancelGrabSilently(_ ids: [Int64]) {
        guard !ids.isEmpty else { return }
        for aid in ids {
            grabWaitTasks[aid]?.cancel()
            grabWaitTasks.removeValue(forKey: aid)
            waitingGrabIDs.remove(aid)
            SLNotifications.shared.cancelGrabBackup(activityId: aid)
        }
        syncKeepAlive()
    }

    func grabNow(activityId: Int64, title: String, img: String, platform: String, accountIDs: [UUID],
                 completion: ((Int, Int) -> Void)? = nil) {
        let store = SLStore.shared
        let productTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !runningActivityIDs.contains(activityId) else {
            store.log("抢购", "「\(productTitle)」正在抢购中，请稍候")
            return
        }
        let names = namesOf(accountIDs)
        store.log("抢购", "⚡ 立即抢购「\(productTitle)」：使用 \(accountIDs.count) 个账号（\(names)）")
        runningActivityIDs.insert(activityId)
        syncKeepAlive()
        Task { [weak self] in
            guard let self = self else { return }
            let sum = await self.executeGrab(activityId: activityId, title: productTitle, img: img, platform: platform,
                                             selectedIDs: accountIDs, prewarm: nil)
            self.runningActivityIDs.remove(activityId)
            store.log("抢购", "⚡ 0元抢购「\(productTitle)」结束：成功 \(sum.success) · 失败 \(sum.failed)")
            self.syncKeepAlive()
            completion?(sum.success, sum.failed)
        }
    }

    // MARK: - 0元抢购：等待流程

    private func startGrabWaitTask(_ task: SLGrabTask) {
        grabWaitTasks[task.activityId]?.cancel()
        if DXTunnelMode.isTakeover {
            // 隧道接管期间由扩展进程执行预约抢购，主 App 不重复等待
            grabWaitTasks.removeValue(forKey: task.activityId)
            waitingGrabIDs.remove(task.activityId)
            return
        }
        waitingGrabIDs.insert(task.activityId)
        grabWaitTasks[task.activityId] = Task { [weak self] in
            await self?.runGrabTask(task)
        }
    }

    private func runGrabTask(_ task: SLGrabTask) async {
        let store = SLStore.shared
        let id = task.activityId
        let title = task.displayTitle
        let target = task.targetAt
        defer {
            grabWaitTasks.removeValue(forKey: id)
            waitingGrabIDs.remove(id)
            syncKeepAlive()
        }

        // 1) 提前 13 秒唤醒（此前只是普通睡眠）
        let preWake = target - SLConfig.preWakeMs
        if DXClock.nowServerMs() < preWake {
            let ok = await preciseWaitUntil(serverMs: preWake, activityId: id)
            guard ok, !Task.isCancelled, store.grabTask(id) != nil else { return }
        }

        // 2) 预热阶段先联网校准服务器时钟
        var resynced = false
        if target - DXClock.nowServerMs() > 400, let a = store.accounts.first(where: { $0.isReady }) {
            resynced = await SLAPI.syncServerClock(session: a.session, userId: a.serverId, activityId: id)
            if resynced {
                store.log("抢购", "\(DXClock.shared.stamp()) 抢购前时间校准：已按服务器时钟校正，进入准点等待")
            } else {
                store.log("抢购", "\(DXClock.shared.stamp()) 抢购前时间校准失败，沿用当前时钟继续等待")
            }
        }

        // 目标时刻映射到单调时钟
        let remainToTarget = target - DXClock.nowServerMs()
        var deadlineNs = DispatchTime.now().uptimeNanoseconds
        if remainToTarget > 0 { deadlineNs += UInt64(remainToTarget) * 1_000_000 }

        // 3) 预热试探：目标前 9 秒每个所选账号各发一次抢购请求（消耗 8 秒冷却 / 试探是否已开抢）
        var boxes: [UUID: SLPrewarmBox] = [:]
        if deadlineNs > DispatchTime.now().uptimeNanoseconds {
            let leadNs = UInt64(SLConfig.prewarmLeadMs) * 1_000_000
            let preAtNs = deadlineNs > leadNs ? deadlineNs - leadNs : 0
            let nowNs0 = DispatchTime.now().uptimeNanoseconds
            if preAtNs > nowNs0 {
                let ok = await preciseWaitNs(preAtNs, activityId: id)
                guard ok, !Task.isCancelled, store.grabTask(id) != nil else { return }
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let leadRemainNs = deadlineNs > nowNs ? deadlineNs - nowNs : 0
            if leadRemainNs >= UInt64(SLConfig.prewarmMinLeadMs) * 1_000_000 {
                let targets = prewarmTargets(task: task)
                if !targets.isEmpty {
                    store.log("抢购", "🔥 预热试探：目标前约 \(SLConfig.prewarmLeadMs / 1000) 秒为 \(targets.count) 个账号各发一次抢购试探（提前消耗 8 秒冷却 / 试探是否已开抢，准点照常再抢）")
                    for acc in targets {
                        let box = SLPrewarmBox()
                        boxes[acc.id] = box
                        Task { [weak self] in
                            await self?.prewarmOne(task: task, account: acc, box: box)
                        }
                    }
                }
            } else if leadRemainNs > 0 {
                let leadSec = max(1, Int64(leadRemainNs / 1_000_000_000))
                store.log("抢购", "⚠ 「\(title)」预热阶段启动偏晚（距目标仅约 \(leadSec) 秒），跳过预热直接等待准点抢购")
            }
        }

        // 4) 等准点
        if deadlineNs > DispatchTime.now().uptimeNanoseconds + 5_000_000 {
            let ok = await preciseWaitNs(deadlineNs, activityId: id)
            guard ok, !Task.isCancelled, store.grabTask(id) != nil else { return }
        }
        let afterNs = DispatchTime.now().uptimeNanoseconds
        let overMs: Int64 = afterNs >= deadlineNs
            ? Int64((afterNs - deadlineNs) / 1_000_000)
            : -Int64((deadlineNs - afterNs) / 1_000_000)

        // 5) 迟到保护：超过 3 秒宽限放弃（避免晚点抢不到还触发账号冷却）
        if overMs > SLConfig.lateGraceMs {
            let lateSec = max(1, overMs / 1000)
            let msg: String
            if resynced && remainToTarget < -SLConfig.lateGraceMs {
                msg = "「\(title)」0元抢购未能启动：校准服务器时钟后发现已过点约 \(lateSec) 秒（超过 \(SLConfig.lateGraceMs / 1000) 秒宽限），已放弃本次抢购；请重新预约"
            } else {
                msg = "「\(title)」0元抢购未能准点启动：被系统延迟约 \(lateSec) 秒（超过 \(SLConfig.lateGraceMs / 1000) 秒宽限），已放弃本次抢购（避免晚点抢不到还触发账号冷却）；请重新预约"
            }
            store.log("抢购", "⚠ \(msg)")
            store.removeGrabTask(id)
            SLNotifications.shared.cancelGrabBackup(activityId: id)
            SLNotifications.shared.notifyText(title: "0元抢购未执行", body: msg)
            return
        }

        // 6) 认领任务（从存储移除，保证不会重复执行）。
        // 以存储中最新的任务为准：等待期间用户可能在「取消定时」里移除了个别账号
        guard let current = store.grabTask(id) else {
            store.log("抢购", "已取消 0 元抢购预约：「\(title)」（到点前取消，未发起抢购）")
            return
        }
        store.removeGrabTask(id)
        SLNotifications.shared.cancelGrabBackup(activityId: id)
        let selectedIDs = current.accountIDs
        let who = selectedIDs.isEmpty ? "全部就绪账号（旧版预约未指定）" : "所选账号 \(selectedIDs.count) 个"
        store.log("抢购", "⚡ 「\(title)」预约时刻 \(SLConfig.fullDateTime(target)) 已到（误差 \(overMs >= 0 ? "+" : "")\(overMs)ms，\(who)），开始抢购")
        runningActivityIDs.insert(id)
        waitingGrabIDs.remove(id)
        syncKeepAlive()

        let sum = await executeGrab(activityId: id, title: title,
                                    img: current.img.isEmpty ? task.img : current.img,
                                    platform: current.platform.isEmpty ? task.platform : current.platform,
                                    selectedIDs: selectedIDs, prewarm: boxes)
        runningActivityIDs.remove(id)
        store.log("抢购", "⚡ 0元抢购「\(title)」结束：成功 \(sum.success) · 失败 \(sum.failed)")
    }

    private func prewarmTargets(task: SLGrabTask) -> [SLAccount] {
        let all = SLStore.shared.accounts
        // 以存储中最新的参与账号为准（等待期间可能在「取消定时」里移除了个别账号）
        let ids = SLStore.shared.grabTask(task.activityId)?.accountIDs ?? task.accountIDs
        let selectAll = ids.isEmpty
        return all.filter { $0.isReady && (selectAll || ids.contains($0.id)) }
    }

    private func prewarmOne(task: SLGrabTask, account acc: SLAccount, box: SLPrewarmBox) async {
        let store = SLStore.shared
        let name = store.displayName(acc)
        let title = task.displayTitle
        let fireNs = DispatchTime.now().uptimeNanoseconds
        let r = await SLAPI.robOrder(session: acc.session, accountId: acc.serverId, activityId: task.activityId)
        let respNs = DispatchTime.now().uptimeNanoseconds
        box.brief = r.brief
        if r.isSuccess {
            box.success = true
            box.orderId = r.orderId
            let timeoutSec = r.orderTimeOutSec > 0 ? r.orderTimeOutSec : SLConfig.defaultOrderTimeOutSec
            let timeoutMin = max(1, Int(ceil(Double(timeoutSec) / 60.0)))
            SLNotifications.shared.notifyGrabSuccess(accountLocalID: acc.id, accountName: name, platform: task.platform,
                                                     productTitle: title, imgUrl: task.img, orderId: r.orderId, timeoutSec: timeoutSec)
            let cost = max(0, Int64((respNs - fireNs) / 1_000_000))
            store.log(name, "✓ 「\(title)」预热试探直接抢购成功（耗时 \(cost)ms），订单号 \(r.orderId.isEmpty ? "-" : r.orderId)，请立即去下单并提交（提交时限约 \(timeoutMin) 分钟，以订单页倒计时为准，超时订单自动关闭）")
        } else if r.isCooldown {
            var sec = r.cooldownSeconds
            if sec <= 0 { sec = SLConfig.defaultCooldownSec }
            box.cooldownUntilNs = respNs + UInt64(sec * 1000 + 150) * 1_000_000
            store.log(name, "🔥 「\(title)」预热试探：触发「\(r.brief)」→ 已把冷却消耗在开抢前，约 \(sec) 秒冷却结束后准点再抢")
        } else {
            store.log(name, "🔥 「\(title)」预热试探：\(r.brief.isEmpty ? "无提示" : r.brief)（准点照常抢购）")
        }
        box.done = true
    }

    /// 用选定账号并发抢购一个商品（预热的冷却/已抢到结果会合并进来）
    private func executeGrab(activityId: Int64, title: String, img: String, platform: String,
                             selectedIDs: [UUID], prewarm: [UUID: SLPrewarmBox]?) async -> (success: Int, failed: Int) {
        let store = SLStore.shared
        let productTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = store.accounts
        let selectAll = selectedIDs.isEmpty
        var ready: [SLAccount] = []
        var skipped: [String] = []
        for a in all {
            if a.isReady {
                if selectAll || selectedIDs.contains(a.id) { ready.append(a) }
            } else if !selectAll && selectedIDs.contains(a.id) {
                skipped.append("\(store.displayName(a))（登录未就绪）")
            }
        }
        if !skipped.isEmpty {
            store.log("抢购", "⚠ 0元抢购「\(productTitle)」跳过不可用账号：\(skipped.joined(separator: "、"))")
        }
        if ready.isEmpty {
            let text = "0元抢购「\(productTitle)」：没有可用账号" + (selectAll ? "" : "（所选账号已删除或未就绪，请重新选择）")
            store.log("抢购", "✗ \(text)")
            SLNotifications.shared.notifyText(title: "0元抢购未执行", body: text)
            return (0, 0)
        }
        let boxes = prewarm
        let results: [Bool] = await withTaskGroup(of: Bool.self) { group in
            for acc in ready {
                group.addTask { [weak self] in
                    guard let self = self else { return false }
                    return await self.grabForAccount(activityId: activityId, title: productTitle, img: img,
                                                     platform: platform, account: acc, prewarm: boxes?[acc.id])
                }
            }
            var out: [Bool] = []
            for await ok in group { out.append(ok) }
            return out
        }
        let success = results.filter { $0 }.count
        let failed = ready.count - success
        return (success, failed)
    }

    private func grabForAccount(activityId: Int64, title: String, img: String, platform: String,
                                account acc: SLAccount, prewarm pw: SLPrewarmBox?) async -> Bool {
        let store = SLStore.shared
        let name = store.displayName(acc)
        var session = acc.session
        var uid = acc.serverId

        if let pw = pw {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if pw.cooldownUntilNs > nowNs {
                let cdRemainMs = Int64((pw.cooldownUntilNs - nowNs) / 1_000_000)
                let waitMs = min(cdRemainMs, SLConfig.maxPrewarmCooldownWaitMs)
                if waitMs > 0 {
                    store.log(name, "⏳ 「\(title)」预热冷却未结束（剩约 \(cdRemainMs)ms），等 \(waitMs)ms 后再抢")
                    try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                }
            }
            if pw.success {
                store.log(name, "✓ 「\(title)」准点确认：预热试探已抢到订单 \(pw.orderId.isEmpty ? "-" : pw.orderId)，不重复抢购")
                return true
            }
        }

        var r = await SLAPI.robOrder(session: session, accountId: uid, activityId: activityId)
        if r.isAuthExpired, acc.hasPassword, let fresh = await relogin(accountID: acc.id) {
            session = fresh.session
            uid = fresh.serverId
            store.log(name, "↻ 登录已过期，已自动重新登录后重试抢购")
            r = await SLAPI.robOrder(session: session, accountId: uid, activityId: activityId)
        }
        var tries = 0
        while !r.isSuccess && r.isCooldown && tries < SLConfig.maxCooldownRetry {
            let sec = r.cooldownSeconds > 0 ? r.cooldownSeconds : SLConfig.defaultCooldownSec
            if sec > SLConfig.maxCooldownWaitSec {
                store.log(name, "⏳ 「\(title)」触发冷却（\(r.brief)），冷却时间较长，本次不自动重试")
                break
            }
            tries += 1
            store.log(name, "⏳ 「\(title)」触发冷却（\(r.brief)），等 \(sec) 秒冷却结束后自动重试第 \(tries) 轮…")
            try? await Task.sleep(nanoseconds: UInt64(sec) * 1_000_000_000 + UInt64(SLConfig.cooldownBufferMs) * 1_000_000)
            if Task.isCancelled { break }
            r = await SLAPI.robOrder(session: session, accountId: uid, activityId: activityId)
            if r.isAuthExpired, acc.hasPassword, let fresh = await relogin(accountID: acc.id) {
                session = fresh.session
                uid = fresh.serverId
                r = await SLAPI.robOrder(session: session, accountId: uid, activityId: activityId)
            }
        }
        if r.isSuccess {
            let timeoutSec = r.orderTimeOutSec > 0 ? r.orderTimeOutSec : SLConfig.defaultOrderTimeOutSec
            let timeoutMin = max(1, Int(ceil(Double(timeoutSec) / 60.0)))
            SLNotifications.shared.notifyGrabSuccess(accountLocalID: acc.id, accountName: name, platform: platform,
                                                     productTitle: title, imgUrl: img, orderId: r.orderId, timeoutSec: timeoutSec)
            store.log(name, "✓ 「\(title)」0元抢购成功，订单号 \(r.orderId.isEmpty ? "-" : r.orderId)，请立即去下单并提交（提交时限约 \(timeoutMin) 分钟，以订单页倒计时为准，超时订单自动关闭）")
            return true
        }
        store.log(name, "✗ 「\(title)」0元抢购失败：\(r.brief)")
        return false
    }

    // MARK: - 试用申请 / 定时

    /// 计算试用「即将开始」商品的开放申请时刻（服务器时钟域）：count_down 到整点 +1.2 秒；否则 transform_time 的下一个 X:01
    func upcomingScheduleAt(for product: SLTrialProduct) async -> Int64 {
        let acc = SLStore.shared.accounts.first(where: { $0.hasSession })
        let d = await SLAPI.fetchActivityDetail(session: acc?.session, userId: acc?.serverId ?? 0, activityId: product.id)
        guard d.ok else { return 0 }
        let now = DXClock.nowServerMs()
        if d.countDown > 0 {
            let base = d.serverDateMs > 0 ? d.serverDateMs : now
            let atServer = base + d.countDown * 1000
            if atServer > now - 1000 { return atServer + 1200 }
        }
        let st = SLStore.shared
        if st.trialApplyCustom {
            return SLConfig.nextHourApplyAt(nowMs: now, hour: st.trialApplyHour,
                                            minute: st.trialApplyMinute, second: st.trialApplySecond)
        }
        let hour = d.requiredApplyHour
        if hour >= 0 { return SLConfig.nextHourApplyAt(nowMs: now, hour: hour, minute: 1) }
        return 0
    }

    /// 把「即将开始」的商品定时（默认全部已填 Cookie 的账号；传入 accountIDs 时只定时选定账号，同商品只保留一条）。返回关联账号数
    @discardableResult
    func scheduleTrialUpcoming(product: SLTrialProduct, targetAt: Int64, accountIDs: [UUID]? = nil) -> Int {
        let store = SLStore.shared
        var targets = store.accounts.filter { $0.hasSession }
        if let ids = accountIDs {
            let picked = Set(ids)
            targets = store.accounts.filter { picked.contains($0.id) && $0.isReady }
        }
        guard !targets.isEmpty, targetAt > 0 else { return 0 }
        let title = product.displayTitle
        var createdAny = false
        var count = 0
        for acc in targets {
            let created = store.upsertTrialJob(accountID: acc.id, product: product, targetAt: targetAt, lastMsg: "即将开始")
            if created { createdAny = true }
            count += 1
        }
        if count > 0 {
            if createdAny {
                store.log("石榴", "⏳ 「\(title)」即将开始：已加入定时申请，将于 \(SLConfig.fullDateTime(targetAt)) 自动申请（\(count) 个账号）")
            } else {
                store.log("石榴", "⏳ 「\(title)」定时申请已更新：\(SLConfig.fullDateTime(targetAt)) 自动申请（\(count) 个账号）")
            }
            if let job = store.trialJob(product.id) { startTrialWaitTask(job: job) }
            syncKeepAlive()
        }
        return count
    }

    /// 批量申请：把「今日名额已满但有库存」的商品按 targetAt（跟随用户试用定时设置）加入定时申请（支持 App 账号与粘贴的批量账号）。
    /// 返回值：加入的账号任务条数（商品数 × 账号数）。
    @discardableResult
    func scheduleBatchAtMidnight(products: [SLTrialProduct], accounts: [SLBatchAccount], targetAt: Int64) -> Int {
        let store = SLStore.shared
        guard targetAt > 0, !accounts.isEmpty, !products.isEmpty else { return 0 }
        var jobs = 0
        var createdAny = false
        for product in products {
            for acc in accounts {
                if let app = store.accounts.first(where: { $0.serverId == acc.serverId && $0.hasSession }) {
                    let created = store.upsertTrialJob(accountID: app.id, product: product, targetAt: targetAt, lastMsg: "今日名额已满，定时申请")
                    if created { createdAny = true }
                } else {
                    let batch = SLTrialBatchAccount(name: acc.name,
                                                    serverId: acc.serverId,
                                                    session: acc.session.isEmpty ? SLBatchAccountParser.dummySession() : acc.session)
                    let created = store.upsertBatchTrialJob(batch: batch, product: product, targetAt: targetAt, lastMsg: "今日名额已满，定时申请")
                    if created { createdAny = true }
                }
                jobs += 1
            }
            if let job = store.trialJob(product.id) { startTrialWaitTask(job: job) }
        }
        if jobs > 0 {
            let action = createdAny ? "已加入" : "已更新"
            store.log("石榴", "⏰ \(products.count) 个今日名额已满但有库存的商品\(action)定时申请：将于 \(SLConfig.fullDateTime(targetAt)) 自动申请（\(accounts.count) 个账号）")
        }
        syncKeepAlive()
        return jobs
    }

    func cancelTrialJob(_ activityId: Int64) {
        let store = SLStore.shared
        guard let job = store.trialJob(activityId) else { return }
        trialWaitTasks[activityId]?.cancel()
        trialWaitTasks.removeValue(forKey: activityId)
        store.removeTrialJob(activityId)
        store.log("石榴", "已取消定时申请任务：「\(job.displayTitle)」")
        syncKeepAlive()
    }

    private func startTrialWaitTask(job: SLTrialJob) {
        trialWaitTasks[job.activityId]?.cancel()
        if DXTunnelMode.isTakeover {
            trialWaitTasks.removeValue(forKey: job.activityId)
            return
        }
        trialWaitTasks[job.activityId] = Task { [weak self] in
            await self?.runTrialJob(activityId: job.activityId)
        }
    }

    /// 用户手动「全部取消定时」：取消全部等待中的 0元抢购预约与试用定时申请
    func cancelAllWaiting() {
        let store = SLStore.shared
        let grabIds = store.grabTasks.map { $0.activityId }
        for id in grabIds { cancelGrab(id) }
        let trialIds = store.trialJobs.map { $0.activityId }
        for id in trialIds { cancelTrialJob(id) }
        if !grabIds.isEmpty || !trialIds.isEmpty {
            store.log("石榴", "已取消全部等待中的定时任务（0元 \(grabIds.count) 个 · 试用 \(trialIds.count) 个）")
        }
        syncKeepAlive()
    }

    /// 用户手动「取消勾选账号的定时」：把选中账号从等待中的 0元预约 / 试用定时中移除；
    /// 某条任务移除后没有剩余账号时整条取消。等待中的任务执行前会重新读取存储里的最新账号列表，移除立即生效。
    func cancelWaitingAccounts(_ accountIDs: Set<UUID>) {
        let store = SLStore.shared
        guard !accountIDs.isEmpty else { return }
        let names = namesOf(Array(accountIDs))
        // 0元抢购预约
        for task in store.grabTasks {
            guard task.accountIDs.contains(where: { accountIDs.contains($0) }) else { continue }
            let kept = task.accountIDs.filter { !accountIDs.contains($0) }
            if kept.isEmpty {
                cancelGrab(task.activityId)
            } else {
                var updated = task
                updated.accountIDs = kept
                store.upsertGrabTask(updated)
                SLNotifications.shared.cancelGrabBackup(activityId: task.activityId)
                SLNotifications.shared.scheduleGrabBackup(for: updated, names: namesOf(kept))
                store.log("抢购", "已取消 \(names) 的 0 元抢购预约「\(task.displayTitle)」，剩余 \(kept.count) 个账号继续等待")
            }
        }
        // 试用定时申请
        for job in store.trialJobs {
            guard job.accountIDs.contains(where: { accountIDs.contains($0) }) else { continue }
            let kept = job.accountIDs.filter { !accountIDs.contains($0) }
            if kept.isEmpty {
                cancelTrialJob(job.activityId)
            } else if let idx = store.trialJobs.firstIndex(where: { $0.activityId == job.activityId }) {
                store.trialJobs[idx].accountIDs = kept
                store.save()
                store.log("石榴", "已取消 \(names) 的定时申请「\(job.displayTitle)」，剩余 \(kept.count) 个账号继续等待")
            }
        }
        syncKeepAlive()
    }

    /// 对单个账号申请一次（含登录失效自动重登并重试一次）
    private func applyOnce(accountID: UUID, product: SLTrialProduct) async -> SLApplyResult {
        let store = SLStore.shared
        guard let acc = store.account(accountID) else {
            return SLApplyResult(outcome: .failed, msg: "账号不存在")
        }
        var r = await SLAPI.apply(session: acc.session, accountId: acc.serverId, activityId: product.id)
        if r.outcome == .authExpired && acc.hasPassword {
            let name = store.displayName(acc)
            store.log(name, "↻ 登录已过期，正在自动重新登录…")
            if let fresh = await relogin(accountID: accountID) {
                store.log(name, "↻ 自动重新登录成功，正在重试申请")
                r = await SLAPI.apply(session: fresh.session, accountId: fresh.serverId, activityId: product.id)
            }
        }
        return r
    }

    /// 用全部（或指定）已有 Cookie 的账号并发申请同一个试用商品
    func applyTrial(_ product: SLTrialProduct, accountIDs: [UUID]? = nil) async -> SLApplySummary {
        let store = SLStore.shared
        let title = product.displayTitle
        if applyingProductIDs.contains(product.id) {
            return SLApplySummary()
        }
        var targets = store.accounts.filter { $0.hasSession }
        if let ids = accountIDs { targets = targets.filter { ids.contains($0.id) } }
        guard !targets.isEmpty else { return SLApplySummary() }
        applyingProductIDs.insert(product.id)
        syncKeepAlive()
        defer {
            applyingProductIDs.remove(product.id)
            syncKeepAlive()
        }
        store.log("石榴", "正在用 \(targets.count) 个账号申请「\(title)」…")
        var outcomes: [SLAccountOutcome] = []
        var success = 0
        var scheduled = 0
        var failed = 0

        await withTaskGroup(of: (UUID, String, SLApplyResult).self) { group in
            for acc in targets {
                let name = store.displayName(acc)
                group.addTask { [weak self] in
                    guard let self = self else {
                        return (acc.id, name, SLApplyResult(outcome: .failed, msg: "内部异常"))
                    }
                    let r = await self.applyOnce(accountID: acc.id, product: product)
                    return (acc.id, name, r)
                }
            }
            for await item in group {
                let (aid, name, r) = item
                outcomes.append(SLAccountOutcome(name: name, result: r))
                switch r.outcome {
                case .success:
                    success += 1
                    store.log(name, "✓ 「\(title)」申请成功\(r.successExtra)")
                case .midnight:
                    scheduled += 1
                    let targetAt = retryAt(msg: r.msg, now: DXClock.nowServerMs())
                    store.log(name, "⏰ 「\(title)」提示需定时再来：\(r.msg) → 定时 \(SLConfig.fullDateTime(targetAt))")
                    let created = store.upsertTrialJob(accountID: aid, product: product, targetAt: targetAt, lastMsg: r.msg)
                    if created {
                        store.log(name, "　↳ 已加入定时申请（同商品只定时一次）：\(SLConfig.fullDateTime(targetAt)) 自动重试")
                    } else {
                        store.log(name, "　↳ 已并入「\(title)」的定时申请（\(SLConfig.fullDateTime(targetAt)) 统一重试）")
                    }
                    if let job = store.trialJob(product.id) { startTrialWaitTask(job: job) }
                    syncKeepAlive()
                case .authExpired:
                    failed += 1
                    let hasPwd = store.account(aid)?.hasPassword == true
                    store.log(name, "✗ 「\(title)」登录失效：\(r.msg)" + (hasPwd ? "（自动重新登录未成功，请到主界面点「编辑」重新登录）" : "（请到主界面点「编辑」重新登录或更新 PHPSESSID）"))
                case .failed:
                    failed += 1
                    store.log(name, "✗ 「\(title)」申请失败：\(r.brief)")
                }
            }
        }
        return SLApplySummary(success: success, scheduled: scheduled, failed: failed, outcomes: outcomes)
    }

    private func waitForTrialTarget(_ target: Int64, activityId: Int64) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            if SLStore.shared.trialJob(activityId) == nil { return false }
            let remain = target - DXClock.nowServerMs()
            if remain <= 0 { return true }
            if remain > 1500 {
                try? await Task.sleep(nanoseconds: UInt64(min(remain - 1300, 1500)) * 1_000_000)
                continue
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(remain) * 1_000_000
            _ = await preciseWaitNs(deadline, activityId: nil)
            if Task.isCancelled { return false }
            return SLStore.shared.trialJob(activityId) != nil
        }
    }

    private func runTrialJob(activityId: Int64) async {
        let store = SLStore.shared
        guard let initial = store.trialJob(activityId) else {
            trialWaitTasks.removeValue(forKey: activityId)
            return
        }
        let title = initial.displayTitle
        if initial.targetAt > DXClock.nowServerMs() {
            let ok = await waitForTrialTarget(initial.targetAt, activityId: activityId)
            guard ok, !Task.isCancelled, store.trialJob(activityId) != nil else {
                if store.trialJob(activityId) == nil {
                    trialWaitTasks.removeValue(forKey: activityId)
                    syncKeepAlive()
                }
                return
            }
        }
        trialWaitTasks.removeValue(forKey: activityId)
        guard let job = store.trialJob(activityId) else { return }
        store.log("石榴", "⏰ 定时申请触发：「\(title)」（\(SLConfig.fullDateTime(job.targetAt))）")

        var success = 0
        var rescheduled = 0
        var failed = 0
        var keep: [UUID] = []
        var keepBatch: [SLTrialBatchAccount] = []
        var nextTarget: Int64 = 0
        var nextMsg = ""
        let product = SLTrialProduct(id: job.activityId, title: job.title, img: job.img, platform: job.platform,
                                     uPrice: "", rPayment: job.price, stock: 0, state: 0, type: 0)

        for aid in job.accountIDs {
            guard let acc0 = store.account(aid) else {
                failed += 1
                store.log("石榴", "✗ 「\(title)」账号已删除，已移出该商品定时")
                continue
            }
            let name = store.displayName(acc0)
            if !acc0.hasSession {
                failed += 1
                store.log(name, "✗ 「\(title)」账号缺少 Cookie，已移出该商品定时")
                continue
            }
            // 逐账号校验是否已申请过（order_trial_id 按账号区分）
            let pre = await SLAPI.fetchActivityDetail(session: acc0.session, userId: acc0.serverId, activityId: job.activityId)
            if pre.ok && pre.orderTrialId > 0 {
                store.log(name, "— 「\(title)」已申请过，跳过定时申请")
                continue
            }
            let r = await applyOnce(accountID: aid, product: product)
            switch r.outcome {
            case .success:
                success += 1
                store.log(name, "✓ 「\(title)」申请成功\(r.successExtra)")
            case .midnight:
                rescheduled += 1
                keep.append(aid)
                let nt = retryAt(msg: r.msg, now: DXClock.nowServerMs())
                nextTarget = nt
                nextMsg = r.msg
                store.log(name, "⏰ 「\(title)」提示需定时再来：\(r.msg) → 定时 \(SLConfig.fullDateTime(nt))")
            case .authExpired:
                failed += 1
                store.log(name, "✗ 「\(title)」登录失效：\(r.msg)")
            case .failed:
                failed += 1
                store.log(name, "✗ 「\(title)」申请失败：\(r.brief)")
            }
        }

        // 批量申请页粘贴的账号（不依赖 App 账号列表）
        for batch in job.batchAccounts ?? [] {
            let label = "\(batch.name.isEmpty ? "ID\(batch.serverId)" : batch.name)(\(batch.serverId))"
            if batch.serverId <= 0 || batch.session.isEmpty {
                failed += 1
                store.log("石榴", "✗ 「\(title)」批量账号 \(label) 缺少用户 ID 或会话，已移出该商品定时")
                continue
            }
            let pre = await SLAPI.fetchActivityDetail(session: batch.session, userId: batch.serverId, activityId: job.activityId)
            if pre.ok && pre.orderTrialId > 0 {
                store.log("批量", "ID \(job.activityId) \(label) — 已申请过，跳过定时申请")
                continue
            }
            let r = await SLAPI.apply(session: batch.session, accountId: batch.serverId, activityId: job.activityId)
            switch r.outcome {
            case .success:
                success += 1
                store.log("批量", "ID \(job.activityId) \(label) ✓ 定时申请成功\(r.msg.isEmpty ? "" : "：\(r.msg)")")
            case .midnight:
                rescheduled += 1
                keepBatch.append(batch)
                let nt = retryAt(msg: r.msg, now: DXClock.nowServerMs())
                nextTarget = nt
                nextMsg = r.msg
                store.log("批量", "⏰ ID \(job.activityId) \(label) 提示需定时再来：\(r.msg) → 定时 \(SLConfig.fullDateTime(nt))")
            case .authExpired:
                failed += 1
                store.log("批量", "ID \(job.activityId) \(label) ✗ 登录失效：\(r.msg)")
            case .failed:
                failed += 1
                store.log("批量", "ID \(job.activityId) \(label) ✗ 申请失败：\(r.brief)")
            }
        }

        if !keep.isEmpty || !keepBatch.isEmpty {
            if let idx = store.trialJobs.firstIndex(where: { $0.activityId == activityId }) {
                store.trialJobs[idx].accountIDs = keep
                store.trialJobs[idx].batchAccounts = keepBatch.isEmpty ? nil : keepBatch
                if nextTarget > 0 { store.trialJobs[idx].targetAt = nextTarget }
                store.trialJobs[idx].lastMsg = nextMsg
                store.save()
                let updated = store.trialJobs[idx]
                let totalKeep = keep.count + keepBatch.count
                store.log("石榴", "　↳ 「\(title)」还有 \(totalKeep) 个账号需再次定时：\(SLConfig.dateTime(updated.targetAt))")
                if updated.targetAt > DXClock.nowServerMs() { startTrialWaitTask(job: updated) }
            }
        } else {
            store.removeTrialJob(activityId)
        }

        var text = "定时申请完成：成功 \(success) · 再次定时 \(rescheduled) · 失败 \(failed)"
        if !store.trialJobs.isEmpty { text += " · 剩余商品任务 \(store.trialJobs.count)" }
        store.log("石榴", "⏰ \(text)")
        SLNotifications.shared.notifyTrialResult(text)
        syncKeepAlive()
    }

    // MARK: - 待提交订单巡检

    /// 订单巡检开关变化 / 授权恢复后调用：重新挂载或停止巡检循环
    func refreshOrderCheck() {
        orderCheckTask?.cancel()
        orderCheckTask = nil
        if SLStore.shared.orderCheckEnabled {
            startOrderCheckLoop()
        }
    }

    func checkIfDue() async {
        let store = SLStore.shared
        guard store.orderCheckEnabled else { return }
        guard store.accounts.contains(where: { $0.isReady }) else { return }
        let now = DXClock.nowServerMs()
        let hm = SLConfig.beijingHourMinute(now)
        if hm.hour >= SLConfig.orderCheckStartHour && hm.hour <= SLConfig.orderCheckEndHour && hm.minute >= SLConfig.orderCheckMinute {
            if store.lastOrderCheckAt == 0 || now - store.lastOrderCheckAt >= 3_600_000 {
                await checkPendingOrders()
            }
        }
    }

    private func startOrderCheckLoop() {
        orderCheckTask?.cancel()
        orderCheckTask = nil
        guard SLStore.shared.orderCheckEnabled, !DXTunnelMode.isTakeover else { return }
        orderCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                guard SLStore.shared.orderCheckEnabled else { return }
                let target = SLConfig.nextOrderCheckAt(nowMs: DXClock.nowServerMs())
                while !Task.isCancelled && DXClock.nowServerMs() < target {
                    let remain = target - DXClock.nowServerMs()
                    let chunk = min(max(remain, 1), 20_000)
                    try? await Task.sleep(nanoseconds: UInt64(chunk) * 1_000_000)
                }
                if Task.isCancelled { return }
                if !SLStore.shared.orderCheckEnabled { return }
                await self?.checkPendingOrders()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// force = true：设置页「立即巡检」手动触发（即使自动巡检开关关闭也执行）
    func checkPendingOrders(force: Bool = false) async {
        let store = SLStore.shared
        guard force || store.orderCheckEnabled else { return }
        let ready = store.accounts.filter { $0.isReady }
        guard !ready.isEmpty else {
            if force { store.log("石榴", "🔍 手动订单巡检：暂无可用账号") }
            return
        }
        var seenList = store.notifiedOrderKeys
        var seenSet = Set(seenList)
        var newCount = 0
        var checked = 0
        var failed = 0
        for acc in ready {
            let name = store.displayName(acc)
            do {
                for pageIndex in 1...5 {
                    let page = try await SLAPI.fetchPendingOrders(session: acc.session, accountId: acc.serverId,
                                                                  pageIndex: pageIndex, pageSize: 20)
                    for order in page.items where order.state == 1 {
                        let key = "\(acc.id.uuidString):\(order.id)"
                        if seenSet.contains(key) { continue }
                        seenSet.insert(key)
                        seenList.append(key)
                        var o = order
                        if let view = await SLAPI.fetchOrderView(session: acc.session, accountId: acc.serverId, orderId: String(order.id)) {
                            if view.state != 1 { continue }
                            o.countDown = view.countDown
                        }
                        newCount += 1
                        SLNotifications.shared.notifyPendingOrder(accountLocalID: acc.id, accountName: name, order: o)
                    }
                    if page.items.count < 20 || pageIndex * 20 >= page.total { break }
                }
                checked += 1
            } catch {
                failed += 1
                store.log("石榴", "⚠ 订单巡检失败（\(name)）：\(error.localizedDescription)")
            }
        }
        if seenList.count > 600 { seenList = Array(seenList.suffix(600)) }
        store.setNotifiedOrderKeys(seenList)
        store.lastOrderCheckAt = DXClock.nowServerMs()
        store.save()
        if newCount > 0 {
            store.log("石榴", "🔔 订单巡检：发现 \(newCount) 个新的待提交订单，已发送带图通知")
        } else if failed < ready.count {
            store.log("石榴", "🔔 订单巡检：已检查 \(checked) 个账号，暂无待提交订单")
        }
    }

    // MARK: - 等待工具

    /// 等待到服务器时刻 target（按服务器时钟分块检查取消 / 任务是否仍在），返回 false 表示已取消
    private func preciseWaitUntil(serverMs target: Int64, activityId: Int64?) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            if let id = activityId, SLStore.shared.grabTask(id) == nil { return false }
            let remain = target - DXClock.nowServerMs()
            if remain <= 0 { return true }
            if remain > 1500 {
                let chunk = min(max(remain - 1300, 1), 1500)
                try? await Task.sleep(nanoseconds: UInt64(chunk) * 1_000_000)
                continue
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(remain) * 1_000_000
            _ = await preciseWaitNs(deadline, activityId: nil)
            return true
        }
    }

    /// 按单调时钟精确等待到 deadlineNs（微睡 + 自旋，误差约 1 毫秒）；等待前检查取消 / 任务是否仍在
    private func preciseWaitNs(_ deadlineNs: UInt64, activityId: Int64?) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            if let id = activityId, SLStore.shared.grabTask(id) == nil { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNs { return true }
            let remainNs = deadlineNs - now
            if remainNs > 1_500_000_000 {
                let chunk = min(remainNs - 1_300_000_000, 1_500_000_000)
                try? await Task.sleep(nanoseconds: chunk)
                continue
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    while true {
                        let n = DispatchTime.now().uptimeNanoseconds
                        if n >= deadlineNs { break }
                        let gap = deadlineNs - n
                        if gap > 20_000_000 {
                            usleep(1000)
                        } else if gap > 4_000_000 {
                            usleep(200)
                        } else if gap > 400_000 {
                            usleep(30)
                        }
                    }
                    continuation.resume()
                }
            }
            return true
        }
    }

    // MARK: - 隧道接管 / 扩展进程同步

    /// 隧道接管状态变化（主 App）：清空本地等待任务并重新登记；接管期间由扩展执行，解除后恢复本地定时
    func tunnelModeChanged() {
        for (_, t) in grabWaitTasks { t.cancel() }
        grabWaitTasks.removeAll()
        waitingGrabIDs.removeAll()
        for (_, t) in trialWaitTasks { t.cancel() }
        trialWaitTasks.removeAll()
        orderCheckTask?.cancel()
        orderCheckTask = nil
        bootstrapped = false
        bootstrap()
    }

    /// 扩展进程每秒调用：把共享状态里的 0 元预约 / 试用定时 / 订单巡检与当前等待 Task 对齐
    func reconcileWithStore() {
        guard !DXTunnelMode.isTakeover else { return }
        let store = SLStore.shared
        let now = DXClock.nowServerMs()

        // 0 元抢购预约
        let grabIds = Set(store.grabTasks.map { $0.activityId })
        for (id, t) in grabWaitTasks where !grabIds.contains(id) {
            t.cancel()
            grabWaitTasks.removeValue(forKey: id)
            waitingGrabIDs.remove(id)
            SLNotifications.shared.cancelGrabBackup(activityId: id)
        }
        for id in waitingGrabIDs where !grabIds.contains(id) { waitingGrabIDs.remove(id) }
        for task in store.grabTasks where grabWaitTasks[task.activityId] == nil {
            if task.targetAt >= now - SLConfig.lateGraceMs {
                startGrabWaitTask(task)
            } else {
                store.removeGrabTask(task.activityId)
                SLNotifications.shared.cancelGrabBackup(activityId: task.activityId)
                let msg = "0元抢购「\(task.displayTitle)」未能启动：已过点（应用与隧道均未运行或超过 \(SLConfig.lateGraceMs / 1000) 秒宽限），已放弃本次抢购"
                store.log("抢购", "⚠ \(msg)")
                SLNotifications.shared.notifyText(title: "0元抢购未执行", body: msg)
            }
        }

        // 试用定时申请
        let trialIds = Set(store.trialJobs.map { $0.activityId })
        for (id, t) in trialWaitTasks where !trialIds.contains(id) {
            t.cancel()
            trialWaitTasks.removeValue(forKey: id)
        }
        for job in store.trialJobs where trialWaitTasks[job.activityId] == nil {
            if job.targetAt > now {
                startTrialWaitTask(job: job)
            } else if now - job.targetAt <= 5 * 60_000 {
                trialWaitTasks[job.activityId] = Task { [weak self] in
                    await self?.runTrialJob(activityId: job.activityId)
                }
            } else {
                let nt = retryAt(msg: job.lastMsg.isEmpty ? "请0点再来" : job.lastMsg, now: now)
                if let idx = store.trialJobs.firstIndex(where: { $0.activityId == job.activityId }) {
                    store.trialJobs[idx].targetAt = nt
                    store.save()
                    let updated = store.trialJobs[idx]
                    store.log("石榴", "⏰ 「\(updated.displayTitle)」定时 \(SLConfig.fullDateTime(job.targetAt)) 因应用与隧道均未运行错过，已顺延到 \(SLConfig.fullDateTime(nt))")
                    if updated.targetAt > DXClock.nowServerMs() { startTrialWaitTask(job: updated) }
                }
            }
        }

        // 待提交订单巡检
        if store.orderCheckEnabled {
            if orderCheckTask == nil { startOrderCheckLoop() }
        } else if orderCheckTask != nil {
            orderCheckTask?.cancel()
            orderCheckTask = nil
        }
    }
}

import Foundation
import SwiftUI

private struct SLSnapshot: Codable {
    var accounts: [SLAccount]?
    var grabTasks: [SLGrabTask]?
    var trialJobs: [SLTrialJob]?
    /// 旧版日志字段：新版本日志走独立共享日志 SharedLogs/sl_run.log，仅用于一次性迁移
    var logs: [SLLogLine]?
    var grabOffsetSec: Int?
    /// 试用定时申请的自定义时间点（北京时间，精确到秒，默认跟随接口提示的 00:01:00 / X:01:00）
    var trialApplyCustom: Bool?
    var trialApplyHour: Int?
    var trialApplyMinute: Int?
    var trialApplySecond: Int?
    /// 搜索 / 列表浏览时缓存的全部商品 ID（用于隐藏批量申请自动取最新 ID）
    var catalogIDs: [Int64]?
    var catalogUpdatedAt: Int64?
    var notifiedOrderKeys: [String]?
    var nextMap: [String: [Int64]]?
    var lastOrderCheckAt: Int64?
    var orderCheckEnabled: Bool?
}

/// 石榴模块独立状态：账号、0元预约、试用定时、偏移秒数等持久化到共享容器 State/sl_state.json，
/// 与大熊模块（State/dx_state.json）完全分开；运行日志走独立共享日志 sl_run.log。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class SLStore {
    static let shared = SLStore()

    var accounts: [SLAccount] = []
    var grabTasks: [SLGrabTask] = []
    var trialJobs: [SLTrialJob] = []
    /// 石榴运行日志（来自 SharedLogs/sl_run.log，主 App 与隧道扩展共享）
    var logs: [SLLogLine] = []
    var grabOffsetSec: Int = SLConfig.defaultGrabOffsetSec
    /// 是否启用自定义「试用定时申请」时间点（关闭时跟随接口提示，默认下一个 00:01 / X:01）
    var trialApplyCustom: Bool = false
    var trialApplyHour: Int = 0
    var trialApplyMinute: Int = 1
    var trialApplySecond: Int = 0
    /// 全部商品 ID 缓存（试用 + 0元抢购），按降序保存，最多 8000 条
    var catalogIDs: [Int64] = []
    var catalogUpdatedAt: Int64 = 0
    var notifiedOrderKeys: [String] = []
    /// 下一波放库存时刻缓存：activityId → [nextAt(服务器时钟域), savedAt(本机毫秒)]
    var nextMap: [Int64: [Int64]] = [:]
    var lastOrderCheckAt: Int64 = 0
    /// 是否开启待提交订单自动巡检（默认开启，设置页可关闭）
    var orderCheckEnabled: Bool = true
    /// 每秒刷新，驱动倒计时
    var nowServerMs: Int64 = DXClock.shared.nowServerMs()

    private let fileURL: URL
    private var lastWriteStamp: String = ""
    private var tickTask: Task<Void, Never>?

    init() {
        fileURL = DXShared.stateURL("sl_state.json")
        load()
        #if !TUNNEL_EXTENSION
        startTicker()
        #endif
    }

    private func startTicker() {
        tickTask?.cancel()
        tickTask = Task {
            while !Task.isCancelled {
                nowServerMs = DXClock.shared.nowServerMs()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func loadLogLines() -> [SLLogLine] {
        SharedLog.shared.load(.slRun).map {
            SLLogLine(account: $0.account, text: $0.text, stamp: $0.stamp)
        }
    }

    func load() {
        guard let data = DXShared.readData(fileURL),
              let snap = try? JSONDecoder().decode(SLSnapshot.self, from: data) else {
            logs = loadLogLines()
            lastWriteStamp = DXShared.fileStamp(fileURL)
            return
        }
        if let old = snap.logs, !old.isEmpty {
            SharedLog.shared.seedIfEmpty(.slRun, entries: old.map {
                SharedLogEntry(stamp: $0.stamp, account: $0.account, text: $0.text)
            })
        }
        let changed = apply(snap)
        logs = loadLogLines()
        lastWriteStamp = DXShared.fileStamp(fileURL)
        if changed { save() }
    }

    @discardableResult
    private func apply(_ snap: SLSnapshot) -> Bool {
        accounts = snap.accounts ?? []
        grabTasks = snap.grabTasks ?? []
        trialJobs = snap.trialJobs ?? []
        grabOffsetSec = max(0, min(60, snap.grabOffsetSec ?? SLConfig.defaultGrabOffsetSec))
        trialApplyCustom = snap.trialApplyCustom ?? false
        trialApplyHour = max(0, min(23, snap.trialApplyHour ?? 0))
        trialApplyMinute = max(0, min(59, snap.trialApplyMinute ?? 1))
        trialApplySecond = max(0, min(59, snap.trialApplySecond ?? 0))
        catalogIDs = (snap.catalogIDs ?? []).filter { $0 > 0 }
        catalogUpdatedAt = snap.catalogUpdatedAt ?? 0
        notifiedOrderKeys = snap.notifiedOrderKeys ?? []
        lastOrderCheckAt = snap.lastOrderCheckAt ?? 0
        orderCheckEnabled = snap.orderCheckEnabled ?? true
        var map: [Int64: [Int64]] = [:]
        for (k, v) in snap.nextMap ?? [:] {
            if let id = Int64(k), v.count >= 1 { map[id] = v }
        }
        nextMap = map
        // 清理旧的手机号伪装备注 / 昵称（界面不展示手机号）
        var changed = false
        for i in accounts.indices {
            if DXConfig.isPhoneLike(accounts[i].remark) {
                accounts[i].remark = ""
                changed = true
            }
            let nick = accounts[i].nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            if nick.range(of: "^(\\+?86)?1[3-9]\\d{9}$", options: .regularExpression) != nil
                || nick.range(of: "^(\\+?86)?1[3-9]\\d[*xX]{4}\\d{4}$", options: .regularExpression) != nil {
                accounts[i].nickname = ""
                changed = true
            }
        }
        return changed
    }

    /// 另一进程（隧道扩展）更新了共享状态文件时同步到内存
    @discardableResult
    func reloadStateIfChanged() -> Bool {
        let stamp = DXShared.fileStamp(fileURL)
        guard !stamp.isEmpty, stamp != lastWriteStamp else { return false }
        guard let data = DXShared.readData(fileURL),
              let snap = try? JSONDecoder().decode(SLSnapshot.self, from: data) else { return false }
        _ = apply(snap)
        lastWriteStamp = stamp
        return true
    }

    func save() {
        var map: [String: [Int64]] = [:]
        for (k, v) in nextMap { map[String(k)] = v }
        let snap = SLSnapshot(accounts: accounts, grabTasks: grabTasks, trialJobs: trialJobs, logs: nil,
                              grabOffsetSec: grabOffsetSec,
                              trialApplyCustom: trialApplyCustom,
                              trialApplyHour: trialApplyHour,
                              trialApplyMinute: trialApplyMinute,
                              trialApplySecond: trialApplySecond,
                              catalogIDs: catalogIDs,
                              catalogUpdatedAt: catalogUpdatedAt,
                              notifiedOrderKeys: notifiedOrderKeys,
                              nextMap: map, lastOrderCheckAt: lastOrderCheckAt,
                              orderCheckEnabled: orderCheckEnabled)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        DXShared.writeData(data, to: fileURL)
        lastWriteStamp = DXShared.fileStamp(fileURL)
    }

    func log(_ account: String, _ text: String) {
        let stamp = DXClock.shared.stamp()
        SharedLog.shared.append(.slRun, account: account, text: text, stamp: stamp)
        let line = SLLogLine(account: account, text: text, stamp: stamp)
        logs.append(line)
        // 多账号并发会产生大量日志：内存与共享文件都保留最近 5000 条
        if logs.count > 5000 { logs.removeFirst(logs.count - 5000) }
    }

    func clearLogs() {
        SharedLog.shared.clear(.slRun)
        logs.removeAll()
    }

    /// 只清空批量申请产生的日志行，保留各账号常规运行日志
    func clearBatchLogs() {
        SharedLog.shared.remove(.slRun) { $0.account == "批量" }
        logs = loadLogLines()
    }

    // MARK: - 账号

    func account(_ id: UUID) -> SLAccount? {
        accounts.first { $0.id == id }
    }

    func indexOf(_ id: UUID) -> Int? {
        accounts.firstIndex { $0.id == id }
    }

    func displayName(_ account: SLAccount) -> String {
        // 优先显示登录时从站点获取的昵称，其次备注，最后才回退「账号N」
        let nick = account.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty && nick != account.phone { return nick }
        let remark = account.remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remark.isEmpty { return remark }
        if let idx = indexOf(account.id) { return "账号\(idx + 1)" }
        return "账号"
    }

    func displayName(id: UUID) -> String {
        if let acc = account(id) { return displayName(acc) }
        return "账号"
    }

    func addAccount(_ account: SLAccount) {
        accounts.append(account)
        save()
        DXScheduler.shared.syncKeepAlive()
    }

    func updateAccount(_ account: SLAccount) {
        guard let idx = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[idx] = account
        save()
    }

    func applyRelogin(accountID: UUID, session: String, userId: Int64, username: String) {
        guard let idx = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        accounts[idx].session = session
        if userId > 0 { accounts[idx].serverId = userId }
        if accounts[idx].nickname.isEmpty && !username.isEmpty { accounts[idx].nickname = username }
        save()
    }

    func deleteAccount(_ id: UUID) {
        accounts.removeAll { $0.id == id }
        for i in grabTasks.indices { grabTasks[i].accountIDs.removeAll { $0 == id } }
        let emptiedGrab = grabTasks.filter { $0.accountIDs.isEmpty }.map { $0.activityId }
        grabTasks.removeAll { $0.accountIDs.isEmpty }
        for i in trialJobs.indices { trialJobs[i].accountIDs.removeAll { $0 == id } }
        trialJobs.removeAll { $0.accountIDs.isEmpty }
        save()
        SLScheduler.shared.cancelGrabSilently(emptiedGrab)
        DXScheduler.shared.syncKeepAlive()
    }

    // MARK: - 0元抢购预约

    func grabTask(_ activityId: Int64) -> SLGrabTask? {
        grabTasks.first { $0.activityId == activityId }
    }

    func upsertGrabTask(_ task: SLGrabTask) {
        if let idx = grabTasks.firstIndex(where: { $0.activityId == task.activityId }) {
            grabTasks[idx] = task
        } else {
            grabTasks.append(task)
        }
        save()
    }

    func removeGrabTask(_ activityId: Int64) {
        grabTasks.removeAll { $0.activityId == activityId }
        save()
    }

    // MARK: - 试用定时

    func trialJob(_ activityId: Int64) -> SLTrialJob? {
        trialJobs.first { $0.activityId == activityId }
    }

    /// 把账号加入某商品的定时申请（同商品只保留一条，多账号合并）。返回是否新建了任务
    @discardableResult
    func upsertTrialJob(accountID: UUID, product: SLTrialProduct, targetAt: Int64, lastMsg: String) -> Bool {
        let title = product.displayTitle
        let price = product.rPayment.isEmpty ? product.uPrice : product.rPayment
        if let idx = trialJobs.firstIndex(where: { $0.activityId == product.id }) {
            if !trialJobs[idx].accountIDs.contains(accountID) { trialJobs[idx].accountIDs.append(accountID) }
            trialJobs[idx].targetAt = targetAt
            trialJobs[idx].lastMsg = lastMsg
            if trialJobs[idx].title.isEmpty { trialJobs[idx].title = title }
            if trialJobs[idx].img.isEmpty { trialJobs[idx].img = product.img }
            if trialJobs[idx].platform.isEmpty { trialJobs[idx].platform = product.platform }
            if trialJobs[idx].price.isEmpty { trialJobs[idx].price = price }
            save()
            return false
        }
        let job = SLTrialJob(activityId: product.id, accountIDs: [accountID], title: title, img: product.img,
                             platform: product.platform, price: price, targetAt: targetAt, lastMsg: lastMsg)
        trialJobs.append(job)
        save()
        return true
    }

    /// 把粘贴的批量账号加入某商品的定时申请（同商品同用户 ID 只保留一条，多账号合并）。返回是否新建了任务
    @discardableResult
    func upsertBatchTrialJob(batch: SLTrialBatchAccount, product: SLTrialProduct, targetAt: Int64, lastMsg: String) -> Bool {
        let title = product.displayTitle
        let price = product.rPayment.isEmpty ? product.uPrice : product.rPayment
        if let idx = trialJobs.firstIndex(where: { $0.activityId == product.id }) {
            var list = trialJobs[idx].batchAccounts ?? []
            if let i = list.firstIndex(where: { $0.serverId == batch.serverId }) {
                list[i] = batch
            } else {
                list.append(batch)
            }
            trialJobs[idx].batchAccounts = list
            trialJobs[idx].targetAt = targetAt
            trialJobs[idx].lastMsg = lastMsg
            if trialJobs[idx].title.isEmpty { trialJobs[idx].title = title }
            if trialJobs[idx].img.isEmpty { trialJobs[idx].img = product.img }
            if trialJobs[idx].platform.isEmpty { trialJobs[idx].platform = product.platform }
            if trialJobs[idx].price.isEmpty { trialJobs[idx].price = price }
            save()
            return false
        }
        let job = SLTrialJob(activityId: product.id, accountIDs: [], batchAccounts: [batch], title: title, img: product.img,
                             platform: product.platform, price: price, targetAt: targetAt, lastMsg: lastMsg)
        trialJobs.append(job)
        save()
        return true
    }

    func removeTrialJob(_ activityId: Int64) {
        trialJobs.removeAll { $0.activityId == activityId }
        save()
    }

    // MARK: - 下一波放库存缓存

    func nextAt(of id: Int64, now: Int64? = nil) -> Int64 {
        guard let v = nextMap[id], let first = v.first else { return 0 }
        let n = now ?? DXClock.shared.nowServerMs()
        if first <= n - 2000 { return 0 }
        return first
    }

    func setNext(id: Int64, nextAt: Int64) {
        nextMap[id] = [nextAt, Int64(Date().timeIntervalSince1970 * 1000)]
        if nextMap.count > 900 {
            // 防止无限增长：保留最近 600 条
            let keys = nextMap.sorted { ($0.value.last ?? 0) > ($1.value.last ?? 0) }.prefix(600).map { $0.key }
            var trimmed: [Int64: [Int64]] = [:]
            for k in keys { trimmed[k] = nextMap[k] }
            nextMap = trimmed
        }
    }

    func setNotifiedOrderKeys(_ keys: [String]) {
        notifiedOrderKeys = keys
    }

    func setGrabOffset(_ sec: Int) {
        grabOffsetSec = max(0, min(60, sec))
        save()
    }

    /// 合并浏览 / 搜索得到的全部商品 ID 到缓存（隐藏批量申请用最新 ID 作为起点）
    func mergeCatalogIDs(_ ids: [Int64]) {
        let valid = ids.filter { $0 > 0 }
        guard !valid.isEmpty else { return }
        var set = Set(catalogIDs)
        set.formUnion(valid)
        catalogIDs = Array(set).sorted(by: >)
        if catalogIDs.count > 8000 { catalogIDs = Array(catalogIDs.prefix(8000)) }
        catalogUpdatedAt = DXClock.nowServerMs()
        save()
    }

    var newestCatalogID: Int64 { catalogIDs.first ?? 0 }

    /// 用最新拉取的试用 + 0 元全部商品替换缓存（刷新缓存 / 一键申请时调用）
    func replaceCatalogIDs(_ ids: [Int64]) {
        let valid = Array(Set(ids.filter { $0 > 0 })).sorted(by: >)
        guard !valid.isEmpty else { return }
        catalogIDs = Array(valid.prefix(8000))
        catalogUpdatedAt = DXClock.nowServerMs()
        save()
    }

    /// 设置「试用定时申请」的定时时间（精确到秒）；开启自定义时，把等待中的试用定时同步改到新的下一个时间点
    func setTrialApplyTime(custom: Bool, hour: Int, minute: Int, second: Int = 0) {
        trialApplyCustom = custom
        trialApplyHour = max(0, min(23, hour))
        trialApplyMinute = max(0, min(59, minute))
        trialApplySecond = max(0, min(59, second))
        if custom {
            let now = DXClock.nowServerMs()
            let target = SLConfig.nextHourApplyAt(nowMs: now, hour: trialApplyHour,
                                                  minute: trialApplyMinute, second: trialApplySecond)
            for i in trialJobs.indices {
                trialJobs[i].targetAt = target
            }
            log("设置", "试用定时申请时间已设为每天 \(trialTimeText)（等待中的定时已同步调整）")
        } else {
            log("设置", "试用定时申请时间已恢复跟随接口提示")
        }
        save()
    }

    var trialTimeText: String {
        SLConfig.trialTimeText(hour: trialApplyHour, minute: trialApplyMinute, second: trialApplySecond)
    }
}

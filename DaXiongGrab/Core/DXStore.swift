import Foundation
import SwiftUI

private struct DXSnapshot: Codable {
    var accounts: [Account] = []
    var jobs: [ScheduledJob] = []
    /// 旧版把运行日志存这里；新版本改为共享日志文件（dx_run.log），仅保留字段用于一次性迁移
    var logs: [LogLine]? = nil
    /// 系统 / 设置日志（关键词提醒、PushPlus、前后台保活等），新版本存共享日志文件 system.log
    var systemLogs: [LogLine]? = nil
    var keepAliveEnabled: Bool = true
    /// 后台保活总开关（用户手动开关，默认开启）
    var keepAliveUserEnabled: Bool? = nil
    /// 后台音频保活通道开关（默认开启，与定位二选一）
    var audioKeepAliveEnabled: Bool? = nil
    /// 后台定位保活通道开关（默认关闭，与音频二选一）
    var locationKeepAliveEnabled: Bool? = nil
    /// VPN 隧道保活开关（开启后由隧道扩展接管定时任务，上划关闭主 App 仍可执行）
    var vpnTunnelEnabled: Bool? = nil
    /// VPN 通道曾被外部原因关闭、等待下次手动打开 App 时提示并切换音频保活
    var vpnExternalClosePending: Bool? = nil
    var alertSettings: DXAlertSettings?
    /// 账号近30天抢购上限（key = 账号 UUID 字符串），旧版数据缺失时为空
    var grabLimits: [String: DXGrabLimit]?
}

/// 全局状态：账号、定时任务持久化到共享容器 State/dx_state.json；运行日志与系统日志走独立共享日志文件。
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class DXStore {
    static let shared = DXStore()

    var accounts: [Account] = []
    var jobs: [ScheduledJob] = []
    /// 大熊运行日志（来自 SharedLogs/dx_run.log，主 App 与隧道扩展共享）
    var logs: [LogLine] = []
    /// 系统 / 设置日志（来自 SharedLogs/system.log，与运行日志互相独立）
    var systemLogs: [LogLine] = []
    var keepAliveEnabled: Bool = true
    /// 后台保活总开关（用户手动开关，默认开启）
    var keepAliveUserEnabled: Bool = true
    /// 后台音频保活通道开关（默认开启，与定位二选一）
    var audioKeepAliveEnabled: Bool = true
    /// 后台定位保活通道开关（默认关闭，与音频二选一）
    var locationKeepAliveEnabled: Bool = false
    /// VPN 隧道扩展保活开关（默认关闭）
    var vpnTunnelEnabled: Bool = false
    /// VPN 通道被外部关闭待提示（跨进程写入，下次手动打开 App 时处理）
    var vpnExternalClosePending: Bool = false
    /// 关键词提醒配置
    var alertSettings: DXAlertSettings = DXAlertSettings()
    /// 近30天抢购上限：账号 UUID 字符串 → 限制信息
    var grabLimits: [String: DXGrabLimit] = [:]
    /// 每秒刷新，驱动倒计时与状态文案
    var nowServerMs: Int64 = DXClock.shared.nowServerMs()

    private let fileURL: URL
    private var lastWriteStamp: String = ""
    private var tickTask: Task<Void, Never>?

    init() {
        fileURL = DXShared.stateURL("dx_state.json")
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

    private func loadLogLines(_ channel: SharedLogChannel) -> [LogLine] {
        SharedLog.shared.load(channel).map { LogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
    }

    func load() {
        guard let data = DXShared.readData(fileURL),
              let snap = try? JSONDecoder().decode(DXSnapshot.self, from: data) else {
            logs = loadLogLines(.dxRun)
            systemLogs = loadLogLines(.system)
            lastWriteStamp = DXShared.fileStamp(fileURL)
            return
        }
        // 旧版日志迁移到共享日志（仅当共享日志为空时写入一次）：
        // 旧版曾把「提醒」与进入后台/回到前台日志混在大熊运行日志里，这里一并迁移到系统日志
        if let old = snap.logs, !old.isEmpty {
            var dxEntries: [SharedLogEntry] = []
            var sysEntries: [SharedLogEntry] = []
            for line in old {
                let isSystemLine = line.account == "提醒"
                    || (line.account == "系统" && (line.text.contains("进入后台") || line.text.contains("回到前台")))
                let entry = SharedLogEntry(stamp: line.stamp, account: line.account, text: line.text)
                if isSystemLine { sysEntries.append(entry) } else { dxEntries.append(entry) }
            }
            SharedLog.shared.seedIfEmpty(.dxRun, entries: dxEntries)
            SharedLog.shared.seedIfEmpty(.system, entries: sysEntries)
        }
        if let oldSys = snap.systemLogs, !oldSys.isEmpty {
            SharedLog.shared.seedIfEmpty(.system, entries: oldSys.map {
                SharedLogEntry(stamp: $0.stamp, account: $0.account, text: $0.text)
            })
        }
        let changed = apply(snap)
        logs = loadLogLines(.dxRun)
        systemLogs = loadLogLines(.system)
        lastWriteStamp = DXShared.fileStamp(fileURL)
        if changed { save() }
    }

    /// 把快照写入内存状态，返回是否需要落盘（账号清理等）
    @discardableResult
    private func apply(_ snap: DXSnapshot) -> Bool {
        var changed = false
        accounts = snap.accounts
        jobs = snap.jobs
        // 清理旧数据里可能重复的同 id 定时
        var seenJobIDs = Set<String>()
        jobs = jobs.filter { seenJobIDs.insert($0.id).inserted }
        keepAliveEnabled = snap.keepAliveEnabled
        keepAliveUserEnabled = snap.keepAliveUserEnabled ?? true
        audioKeepAliveEnabled = snap.audioKeepAliveEnabled ?? true
        locationKeepAliveEnabled = snap.locationKeepAliveEnabled ?? false
        vpnTunnelEnabled = snap.vpnTunnelEnabled ?? false
        vpnExternalClosePending = snap.vpnExternalClosePending ?? false
        alertSettings = snap.alertSettings ?? DXAlertSettings()
        let now = DXClock.shared.nowServerMs()
        grabLimits = (snap.grabLimits ?? [:]).filter { $0.value.untilMs > now }
        // 清理已不存在账号的限制记录
        let validIDs = Set(accounts.map { $0.id.uuidString })
        grabLimits = grabLimits.filter { validIDs.contains($0.key) }
        // 清理手机号伪装的用户名，与安卓一致：界面绝不显示手机号
        for i in accounts.indices {
            if DXConfig.isPhoneLike(accounts[i].name) {
                accounts[i].name = ""
                changed = true
            }
            if let r = accounts[i].remark, DXConfig.isPhoneLike(r) {
                accounts[i].remark = nil
                changed = true
            }
            // 限制已到期的账号恢复空闲状态
            if accounts[i].state == .limited && grabLimits[accounts[i].id.uuidString] == nil {
                accounts[i].state = .idle
                accounts[i].statusNote = ""
                changed = true
            }
        }
        return changed
    }

    /// 另一进程（隧道扩展）更新了共享状态文件时同步到内存（每 1 秒轮询调用）
    @discardableResult
    func reloadStateIfChanged() -> Bool {
        let stamp = DXShared.fileStamp(fileURL)
        guard !stamp.isEmpty, stamp != lastWriteStamp else { return false }
        guard let data = DXShared.readData(fileURL),
              let snap = try? JSONDecoder().decode(DXSnapshot.self, from: data) else { return false }
        _ = apply(snap)
        lastWriteStamp = stamp
        return true
    }

    func save() {
        let snap = DXSnapshot(accounts: accounts, jobs: jobs, logs: nil, systemLogs: nil,
                              keepAliveEnabled: keepAliveEnabled,
                              keepAliveUserEnabled: keepAliveUserEnabled,
                              audioKeepAliveEnabled: audioKeepAliveEnabled,
                              locationKeepAliveEnabled: locationKeepAliveEnabled,
                              vpnTunnelEnabled: vpnTunnelEnabled,
                              vpnExternalClosePending: vpnExternalClosePending,
                              alertSettings: alertSettings,
                              grabLimits: grabLimits)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        DXShared.writeData(data, to: fileURL)
        lastWriteStamp = DXShared.fileStamp(fileURL)
    }

    // MARK: - 近30天抢购上限

    /// 当前生效的抢购限制（过期后自动视为恢复，不修改状态，供视图安全读取）
    func grabLimit(accountID: UUID) -> DXGrabLimit? {
        guard let limit = grabLimits[accountID.uuidString] else { return nil }
        guard limit.untilMs > DXClock.shared.nowServerMs() else { return nil }
        return limit
    }

    /// 记录账号被站点限制到 untilMs
    func setGrabLimit(accountID: UUID, _ limit: DXGrabLimit) {
        guard accounts.contains(where: { $0.id == accountID }) else { return }
        grabLimits[accountID.uuidString] = limit
        save()
    }

    /// 清除账号的抢购限制（到期后手动刷新或重新登录时调用）
    func clearGrabLimit(accountID: UUID) {
        if grabLimits.removeValue(forKey: accountID.uuidString) != nil { save() }
    }

    /// 清理已过期的限制记录，并把对应账号状态恢复为空闲
    func pruneExpiredGrabLimits() {
        let now = DXClock.shared.nowServerMs()
        let before = grabLimits.count
        grabLimits = grabLimits.filter { $0.value.untilMs > now }
        var changed = grabLimits.count != before
        for i in accounts.indices where accounts[i].state == .limited && grabLimits[accounts[i].id.uuidString] == nil {
            accounts[i].state = .idle
            accounts[i].statusNote = ""
            changed = true
        }
        if changed { save() }
    }

    func log(_ account: String, _ text: String) {
        let stamp = DXClock.shared.stamp()
        SharedLog.shared.append(.dxRun, account: account, text: text, stamp: stamp)
        let line = LogLine(account: account, text: text, stamp: stamp)
        logs.append(line)
        // 多账号并发会产生大量日志：内存与共享文件都保留最近 5000 条
        if logs.count > 5000 { logs.removeFirst(logs.count - 5000) }
    }

    func clearLogs() {
        SharedLog.shared.clear(.dxRun)
        logs.removeAll()
    }

    /// 系统 / 设置日志（只显示在「设置」标签，独立文件 SharedLogs/system.log）
    func logSystem(_ account: String, _ text: String) {
        let stamp = DXClock.shared.stamp()
        SharedLog.shared.append(.system, account: account, text: text, stamp: stamp)
        let line = LogLine(account: account, text: text, stamp: stamp)
        systemLogs.append(line)
        if systemLogs.count > 3000 { systemLogs.removeFirst(systemLogs.count - 3000) }
    }

    func clearSystemLogs() {
        SharedLog.shared.clear(.system)
        systemLogs.removeAll()
    }

    func account(_ id: UUID) -> Account? {
        accounts.first { $0.id == id }
    }

    func indexOf(_ id: UUID) -> Int? {
        accounts.firstIndex { $0.id == id }
    }

    func displayName(_ account: Account) -> String {
        let nick = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty && !DXConfig.isPhoneLike(nick) { return nick }
        let remark = (account.remark ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !remark.isEmpty && !DXConfig.isPhoneLike(remark) { return remark }
        if let idx = indexOf(account.id) { return "用户\(idx + 1)" }
        return "用户"
    }

    func addAccount() -> Account {
        let a = Account(productId: DXConfig.defaultProductID)
        accounts.append(a)
        save()
        return a
    }

    func deleteAccount(_ id: UUID) {
        DXScheduler.shared.cancelJob(accountID: id)
        accounts.removeAll { $0.id == id }
        grabLimits.removeValue(forKey: id.uuidString)
        save()
    }

    func updateAccount(_ account: Account) {
        guard let idx = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[idx] = account
        save()
    }

    /// 某账号全部定时任务（按触发时间升序，最多 2 个）
    func jobs(for accountID: UUID) -> [ScheduledJob] {
        jobs.filter { $0.accountID == accountID }
            .sorted { $0.targetServerAt < $1.targetServerAt }
    }

    /// 某账号最近的一个定时任务
    func job(for accountID: UUID) -> ScheduledJob? {
        jobs(for: accountID).first
    }

    func job(id: String) -> ScheduledJob? {
        jobs.first { $0.id == id }
    }

    /// 写入/替换一条定时（同账号 + 同触发时间视为同一条，不覆盖该账号的其他定时）
    func setJob(_ job: ScheduledJob) {
        jobs.removeAll { $0.id == job.id }
        jobs.append(job)
        jobs.sort { $0.targetServerAt < $1.targetServerAt }
        save()
    }

    func removeJob(_ job: ScheduledJob) {
        jobs.removeAll { $0.id == job.id }
        save()
    }

    func removeJobs(for accountID: UUID) {
        jobs.removeAll { $0.accountID == accountID }
        save()
    }

    func removeAllJobs() {
        jobs.removeAll()
        save()
    }

    /// 兼容旧调用：移除某账号全部定时
    func removeJob(_ accountID: UUID) {
        removeJobs(for: accountID)
    }

    /// 供 SwiftUI 行视图直接绑定账号字段，避免本地草稿与自动重登结果互相覆盖
    subscript(accountID id: UUID, field key: WritableKeyPath<Account, String>) -> String {
        get { account(id)?[keyPath: key] ?? "" }
        set {
            guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
            accounts[idx][keyPath: key] = newValue
            save()
        }
    }
}

import Foundation
import SwiftUI

private struct DXSnapshot: Codable {
    var accounts: [Account] = []
    var jobs: [ScheduledJob] = []
    var logs: [LogLine] = []
    /// 系统 / 设置日志（关键词提醒、PushPlus、前后台保活等），只在「设置」标签展示
    var systemLogs: [LogLine]? = nil
    var keepAliveEnabled: Bool = true
    /// 后台保活总开关（用户手动开关，默认开启）
    var keepAliveUserEnabled: Bool? = nil
    /// 后台音频保活通道开关（默认开启，与定位二选一）
    var audioKeepAliveEnabled: Bool? = nil
    /// 后台定位保活通道开关（默认关闭，与音频二选一）
    var locationKeepAliveEnabled: Bool? = nil
    var alertSettings: DXAlertSettings?
    /// 账号近30天抢购上限（key = 账号 UUID 字符串），旧版数据缺失时为空
    var grabLimits: [String: DXGrabLimit]?
}

/// 全局状态：账号、定时任务、运行日志持久化到 Documents/dx_state.json。
@MainActor
@Observable
final class DXStore {
    static let shared = DXStore()

    var accounts: [Account] = []
    var jobs: [ScheduledJob] = []
    var logs: [LogLine] = []
    /// 系统 / 设置日志，与模块运行日志分开
    var systemLogs: [LogLine] = []
    var keepAliveEnabled: Bool = true
    /// 后台保活总开关（用户手动开关，默认开启）
    var keepAliveUserEnabled: Bool = true
    /// 后台音频保活通道开关（默认开启，与定位二选一）
    var audioKeepAliveEnabled: Bool = true
    /// 后台定位保活通道开关（默认关闭，与音频二选一）
    var locationKeepAliveEnabled: Bool = false
    /// 关键词提醒配置
    var alertSettings: DXAlertSettings = DXAlertSettings()
    /// 近30天抢购上限：账号 UUID 字符串 → 限制信息
    var grabLimits: [String: DXGrabLimit] = [:]
    /// 每秒刷新，驱动倒计时与状态文案
    var nowServerMs: Int64 = DXClock.shared.nowServerMs()

    private let fileURL: URL
    private var lastLogSave: Date = .distantPast
    private var tickTask: Task<Void, Never>?

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = docs.appendingPathComponent("dx_state.json")
        load()
        startTicker()
    }

    private func startTicker() {
        tickTask?.cancel()
        tickTask = Task { @MainActor in
            while !Task.isCancelled {
                nowServerMs = DXClock.shared.nowServerMs()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let snap = try? JSONDecoder().decode(DXSnapshot.self, from: data) else { return }
        accounts = snap.accounts
        jobs = snap.jobs
        // 清理旧数据里可能重复的同 id 定时
        var seenJobIDs = Set<String>()
        jobs = jobs.filter { seenJobIDs.insert($0.id).inserted }
        keepAliveEnabled = snap.keepAliveEnabled
        keepAliveUserEnabled = snap.keepAliveUserEnabled ?? true
        audioKeepAliveEnabled = snap.audioKeepAliveEnabled ?? true
        locationKeepAliveEnabled = snap.locationKeepAliveEnabled ?? false
        alertSettings = snap.alertSettings ?? DXAlertSettings()
        systemLogs = snap.systemLogs ?? []
        let now = DXClock.shared.nowServerMs()
        grabLimits = (snap.grabLimits ?? [:]).filter { $0.value.untilMs > now }
        // 清理已不存在账号的限制记录
        let validIDs = Set(accounts.map { $0.id.uuidString })
        grabLimits = grabLimits.filter { validIDs.contains($0.key) }
        // 兼容旧版本：把混在大熊日志里的「提醒 / 前后台系统」日志迁移到系统日志
        var dxLogs: [LogLine] = []
        var movedSystem: [LogLine] = []
        for line in snap.logs {
            let isSystemLine = line.account == "提醒"
                || (line.account == "系统" && (line.text.contains("进入后台") || line.text.contains("回到前台")))
            if isSystemLine { movedSystem.append(line) } else { dxLogs.append(line) }
        }
        var changed = false
        if movedSystem.isEmpty {
            logs = snap.logs
        } else {
            logs = dxLogs
            systemLogs = movedSystem + systemLogs
            if systemLogs.count > 3000 { systemLogs.removeFirst(systemLogs.count - 3000) }
            changed = true
        }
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
        if changed { save() }
    }

    func save() {
        let snap = DXSnapshot(accounts: accounts, jobs: jobs, logs: logs, systemLogs: systemLogs,
                              keepAliveEnabled: keepAliveEnabled,
                              keepAliveUserEnabled: keepAliveUserEnabled,
                              audioKeepAliveEnabled: audioKeepAliveEnabled,
                              locationKeepAliveEnabled: locationKeepAliveEnabled,
                              alertSettings: alertSettings,
                              grabLimits: grabLimits)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: fileURL, options: .atomic)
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
        let line = LogLine(account: account, text: text, stamp: DXClock.shared.stamp())
        logs.append(line)
        // 多账号并发会产生大量日志：保留最近 5000 条
        if logs.count > 5000 { logs.removeFirst(logs.count - 5000) }
        let now = Date()
        if now.timeIntervalSince(lastLogSave) >= 1.0 {
            lastLogSave = now
            save()
        }
    }

    func clearLogs() {
        logs.removeAll()
        save()
    }

    /// 系统 / 设置日志（只显示在「设置」标签）
    func logSystem(_ account: String, _ text: String) {
        let line = LogLine(account: account, text: text, stamp: DXClock.shared.stamp())
        systemLogs.append(line)
        if systemLogs.count > 3000 { systemLogs.removeFirst(systemLogs.count - 3000) }
        let now = Date()
        if now.timeIntervalSince(lastLogSave) >= 1.0 {
            lastLogSave = now
            save()
        }
    }

    func clearSystemLogs() {
        systemLogs.removeAll()
        save()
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

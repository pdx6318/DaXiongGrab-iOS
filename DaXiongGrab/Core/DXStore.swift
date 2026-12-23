import Foundation
import SwiftUI

private struct DXSnapshot: Codable {
    var accounts: [Account] = []
    var jobs: [ScheduledJob] = []
    var logs: [LogLine] = []
    /// 系统 / 设置日志（关键词提醒、PushPlus、前后台保活等），只在「设置」标签展示
    var systemLogs: [LogLine]? = nil
    var keepAliveEnabled: Bool = true
    var alertSettings: DXAlertSettings?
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
    /// 关键词提醒配置
    var alertSettings: DXAlertSettings = DXAlertSettings()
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
        keepAliveEnabled = snap.keepAliveEnabled
        alertSettings = snap.alertSettings ?? DXAlertSettings()
        systemLogs = snap.systemLogs ?? []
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
            if systemLogs.count > 600 { systemLogs.removeFirst(systemLogs.count - 600) }
            changed = true
        }
        // 清理手机号伪装的用户名，与安卓一致：界面绝不显示手机号
        for i in accounts.indices where DXConfig.isPhoneLike(accounts[i].name) {
            accounts[i].name = ""
            changed = true
        }
        if changed { save() }
    }

    func save() {
        let snap = DXSnapshot(accounts: accounts, jobs: jobs, logs: logs, systemLogs: systemLogs,
                              keepAliveEnabled: keepAliveEnabled, alertSettings: alertSettings)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func log(_ account: String, _ text: String) {
        let line = LogLine(account: account, text: text, stamp: DXClock.shared.stamp())
        logs.append(line)
        if logs.count > 600 { logs.removeFirst(logs.count - 600) }
        let now = Date()
        if now.timeIntervalSince(lastLogSave) >= 0.5 {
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
        if systemLogs.count > 600 { systemLogs.removeFirst(systemLogs.count - 600) }
        let now = Date()
        if now.timeIntervalSince(lastLogSave) >= 0.5 {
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
        if !account.name.isEmpty { return account.name }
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
        save()
    }

    func updateAccount(_ account: Account) {
        guard let idx = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[idx] = account
        save()
    }

    func job(for accountID: UUID) -> ScheduledJob? {
        jobs.first { $0.accountID == accountID }
    }

    func setJob(_ job: ScheduledJob) {
        jobs.removeAll { $0.accountID == job.accountID }
        jobs.append(job)
        save()
    }

    func removeJob(_ accountID: UUID) {
        jobs.removeAll { $0.accountID == accountID }
        save()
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

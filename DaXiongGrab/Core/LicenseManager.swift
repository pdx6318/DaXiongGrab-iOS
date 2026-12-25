import Foundation
import SwiftUI

enum LicenseState: String {
    case active
    case expired
    case unactivated
    case revoked
}

/// 当前授权状态快照
struct LicenseStatus: Equatable {
    let state: LicenseState
    let now: Int64
    let expireAt: Int64
    let activatedAt: Int64
    let cardId: String
    let deviceCode: String
    let minutes: Int
    let deviceGrant: Bool
    /// 是否离线激活（连不上授权服务器时凭卡密签名激活，联网同步成功后为 false）
    let offline: Bool
    /// 是否处于后台开启的「全员限时免费」期
    let freeAccess: Bool
    let message: String

    var isActive: Bool { state == .active }

    var remainMs: Int64 {
        if freeAccess { return 0 }
        return max(0, expireAt - now)
    }
}

/// 授权管理（对齐安卓 LicenseManager）：
/// - 卡密激活：卡密自带时长，从激活成功那一刻起算；后台清单可覆盖时长 / 到期时间 / 作废 / 绑定
/// - 设备直授：清单 devices[设备码].exp 直接给到期时间
/// - 限时免费：清单 free=true 时所有设备直接可用
/// - 新用户试用：清单 trialMin>0 时，从未激活过的新设备首次联网自动获得一次试用
/// - 例行复验：每 30 分钟联网同步一次清单（作废 / 停用 / 续期 / 到期立即生效）
#if TUNNEL_EXTENSION
@DXEngineActor
#else
@MainActor
#endif
@Observable
final class LicenseManager {
    static let shared = LicenseManager()

    private(set) var status: LicenseStatus
    /// 最近一次同步失败原因（成功为空串）
    private(set) var lastSyncError: String = ""
    /// 最近一次同步成功的时间（毫秒时间戳）
    private(set) var lastSyncedAt: Int64 = 0
    private(set) var activating: Bool = false
    private(set) var syncing: Bool = false

    private static let lastSeenPersistIntervalMs: Int64 = 30_000
    private static let syncThrottleMs: Int64 = 15_000
    /// 例行复验间隔：每 30 分钟联网校验一次卡密 / 设备状态
    static let periodicSyncMs: Int64 = 30 * 60_000

    /// 最近一次同步成功的单调时钟（ms）
    private var lastSyncElapsed: Int64 = -1
    /// 最近一次联网尝试（成功或失败）的单调时钟，用于 30 分钟复验节流与失败退避
    private var lastAttemptElapsed: Int64 = -1
    private var loopTask: Task<Void, Never>?
    private var syncInFlight = false

    private init() {
        status = Self.evaluateStatus()
    }

    // MARK: - 本地状态判定（不联网）

    /// 本地状态判定（不联网）；同时推进防回拨时间戳
    static func evaluateStatus() -> LicenseStatus {
        var now = LicenseServerClock.now()
        let code = LicenseDeviceInfo.code()
        guard var r = LicenseStore.shared.load() else {
            return LicenseStatus(state: .unactivated, now: now, expireAt: 0, activatedAt: 0, cardId: "",
                                 deviceCode: code, minutes: 0, deviceGrant: false, offline: false,
                                 freeAccess: false, message: "尚未激活")
        }
        if now < r.lastSeen {
            // 系统时间被往回调：以已记录的最大可信时间为准
            now = r.lastSeen
        } else if now - r.lastSeen >= lastSeenPersistIntervalMs {
            r.lastSeen = now
            LicenseStore.shared.save(r)
        }
        // 被后台停用（设备停用 / 卡密作废 / 卡密绑定其他设备）：优先级最高，免费模式下也必须立即锁定
        if r.blocked {
            let reason = r.blockedReason.isEmpty ? "授权已被停用" : r.blockedReason
            return LicenseStatus(state: .revoked, now: now, expireAt: r.expireAt, activatedAt: r.activatedAt,
                                 cardId: r.cardId, deviceCode: code, minutes: r.minutes, deviceGrant: r.deviceGrant,
                                 offline: r.offline, freeAccess: false, message: reason)
        }
        // 全员限时免费：未被单独停用的设备直接可用（关闭免费后按原状态恢复）
        if r.freeAccess {
            return LicenseStatus(state: .active, now: now, expireAt: r.expireAt, activatedAt: r.activatedAt,
                                 cardId: r.cardId, deviceCode: code, minutes: r.minutes, deviceGrant: r.deviceGrant,
                                 offline: r.offline, freeAccess: true, message: "限时免费使用中")
        }
        if now >= r.expireAt {
            return LicenseStatus(state: .expired, now: now, expireAt: r.expireAt, activatedAt: r.activatedAt,
                                 cardId: r.cardId, deviceCode: code, minutes: r.minutes, deviceGrant: r.deviceGrant,
                                 offline: r.offline, freeAccess: false, message: "授权已到期")
        }
        return LicenseStatus(state: .active, now: now, expireAt: r.expireAt, activatedAt: r.activatedAt,
                             cardId: r.cardId, deviceCode: code, minutes: r.minutes, deviceGrant: r.deviceGrant,
                             offline: r.offline, freeAccess: false, message: "")
    }

    /// 仅按本地共享授权记录刷新状态（不联网；隧道扩展每秒校验用）
    @discardableResult
    func refreshLocalStatus() -> LicenseStatus {
        status = Self.evaluateStatus()
        return status
    }

    /// 是否到了 30 分钟例行复验时间（基于单调时钟；进程刚启动视为到期，立即校验一次）
    func isPeriodicCheckDue() -> Bool {
        let now = LicenseServerClock.uptimeMs()
        let base = max(lastSyncElapsed, lastAttemptElapsed)
        return base < 0 || now < base || now - base >= Self.periodicSyncMs
    }

    // MARK: - 启动与循环

    /// 开始运行：立即刷新本地状态并异步联网同步一次，随后每 10 秒刷新倒计时、到点自动复验
    func start() {
        guard loopTask == nil else { return }
        status = Self.evaluateStatus()
        loopTask = Task { [weak self] in
            guard let self else { return }
            await self.sync(force: false)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
                if Task.isCancelled { break }
                self.tick()
            }
        }
    }

    /// 供 `.task { await manager.startAsync() }` 跨隔离调用
    func startAsync() async {
        start()
    }

    /// 回到前台时调用
    func onForeground() {
        status = Self.evaluateStatus()
        Task { [weak self] in
            guard let self else { return }
            await self.sync(force: false)
        }
    }

    private func tick() {
        let prev = status
        let now = Self.evaluateStatus()
        status = now
        if isPeriodicCheckDue() {
            Task { [weak self] in
                await self?.sync(force: false)
            }
        } else if now.state == .expired && prev.state == .active {
            // 刚到期：立即联网复验一次（后台可能已续期 / 改为限时免费）
            Task { [weak self] in
                await self?.sync(force: true)
            }
        }
    }

    // MARK: - 联网同步

    /// 联网同步授权清单（带 15 秒节流）。返回本次是否真的同步成功。
    @discardableResult
    func sync(force: Bool = false) async -> Bool {
        if syncInFlight { return false }
        let elapsed = LicenseServerClock.uptimeMs()
        let last = max(lastSyncElapsed, lastAttemptElapsed)
        if !force && last >= 0 && elapsed >= last && elapsed - last < Self.syncThrottleMs {
            status = Self.evaluateStatus()
            return false
        }
        syncInFlight = true
        syncing = true
        lastAttemptElapsed = elapsed
        defer {
            syncInFlight = false
            syncing = false
        }
        do {
            let st = try await syncBlocking()
            status = st
            lastSyncError = ""
            lastSyncedAt = LicenseServerClock.wallMs()
            return true
        } catch let e as LicenseError {
            lastSyncError = e.message.isEmpty ? "同步授权失败" : e.message
            status = Self.evaluateStatus()
            return false
        } catch {
            lastSyncError = "同步授权失败"
            status = Self.evaluateStatus()
            return false
        }
    }

    /// 联网同步授权清单并应用（对应安卓 syncBlocking）
    private func syncBlocking() async throws -> LicenseStatus {
        let m = try await LicenseAPI.fetchManifest()
        lastSyncElapsed = LicenseServerClock.uptimeMs()
        LicenseServerClock.sync(offset: m.serverOffsetMs)
        let now = LicenseServerClock.now()

        let devices = m.payload["devices"] as? [String: Any]
        let cards = m.payload["cards"] as? [String: Any]
        let freeMode = licenseBool(m.payload["free"])
        var trialMin = licenseInt(m.payload["trialMin"])
        if trialMin < 0 { trialMin = 0 }
        if trialMin > LicenseConfig.maxCardMinutes { trialMin = LicenseConfig.maxCardMinutes }
        let myCode = LicenseDeviceInfo.code()
        var r = LicenseStore.shared.load()

        // 反代 / CDN 缓存了旧清单：比本机已应用过的清单还旧就忽略
        if let existing = r, existing.manifestAt > 0, m.updatedAt > 0, m.updatedAt < existing.manifestAt {
            return Self.evaluateStatus()
        }

        // ---------------- 全员限时免费：所有设备直接可用 ----------------
        // 不改写原有的卡密作废 / 设备停用标记，关闭免费后下一次同步按清单原状态恢复判定
        if freeMode {
            if r == nil {
                var nr = AuthRecord()
                nr.deviceCode = myCode
                nr.activatedAt = now
                r = nr
            }
            r!.freeAccess = true
            // 免费模式下后台对该设备单独点「停用」：立即锁定（恢复后下一次同步自动解除）
            let d = devices?[myCode] as? [String: Any]
            let banned = d.map { licenseBool($0["ban"]) } ?? false
            r!.blocked = banned
            r!.blockedReason = banned ? "该设备已被停用，请联系卖家" : ""
            if now > r!.lastSeen { r!.lastSeen = now }
            if m.updatedAt > r!.manifestAt { r!.manifestAt = m.updatedAt }
            r!.offline = false
            LicenseStore.shared.save(r!)
            // 免费模式下也上报（state=free）：后台记录注册时间，设备授权列表显示「免费中」
            if r!.cardId.isEmpty {
                LicenseReporter.reportAsync(record: r!, state: "free")
            }
            return Self.evaluateStatus()
        }

        var blocked = false
        var reason = ""

        // 首次联网且清单里已有本机设备记录：直接建档（即使已过期 / 已停用也建，避免被当成新用户重复领试用）
        if r == nil, let d0 = devices?[myCode] as? [String: Any] {
            var nr = AuthRecord()
            nr.deviceCode = myCode
            nr.activatedAt = now
            nr.expireAt = max(1, licenseInt64(d0["exp"]))
            nr.deviceGrant = !licenseBool(d0["ban"])
            nr.lastSeen = now
            r = nr
        }

        if var rec = r {
            rec.freeAccess = false
            if !rec.cardId.isEmpty {
                if let c = cards?[rec.cardId] as? [String: Any] {
                    if licenseBool(c["revoke"]) {
                        rec.cardRevoked = true
                        blocked = true
                        reason = "该卡密已作废，请联系卖家"
                    } else {
                        rec.cardRevoked = false
                        let bind = licenseString(c["bind"]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        if !bind.isEmpty && bind != myCode {
                            blocked = true
                            reason = "该卡密已绑定其他设备"
                        } else {
                            // 后台「改到期 / 批量加减时长」：以清单里的到期时间与卡面时长为准
                            let cexp = licenseInt64(c["exp"])
                            if cexp > 0 { rec.expireAt = cexp }
                            let cmin = licenseInt(c["min"])
                            if cmin > 0 && cmin <= LicenseConfig.maxCardMinutes { rec.minutes = cmin }
                        }
                    }
                } else if rec.cardRevoked {
                    // 已确认作废过的卡密即使清单里记录被误删也保持锁定（后台「恢复」后可解除）
                    blocked = true
                    reason = "该卡密已作废，请联系卖家"
                }
            }

            let d = devices?[myCode] as? [String: Any]
            if !blocked && rec.cardId.isEmpty {
                // 设备授权 / 试用记录：以 devices[设备码] 为准（可延长、缩短、停用）
                if let d {
                    if licenseBool(d["ban"]) {
                        blocked = true
                        reason = "该设备已被停用，请联系卖家"
                    } else {
                        let exp = licenseInt64(d["exp"])
                        if exp <= 0 {
                            blocked = true
                            reason = "该设备未授权，请联系卖家"
                        } else {
                            rec.expireAt = exp
                            rec.deviceGrant = true
                        }
                    }
                } else if rec.deviceGrant {
                    blocked = true
                    reason = "该设备未授权，请联系卖家"
                }
                // 试用记录未登记到设备表时按本地到期时间自然到期
            } else if !blocked, let d {
                // 卡密激活的设备若后台另外给了设备授权：只延长不缩短
                if licenseBool(d["ban"]) {
                    blocked = true
                    reason = "该设备已被停用，请联系卖家"
                } else {
                    let exp = licenseInt64(d["exp"])
                    if exp > rec.expireAt { rec.expireAt = exp }
                }
            }

            // 免费期建档的纯免费记录（无到期时间）在关闭免费后按「已到期」处理
            if rec.expireAt <= 0 { rec.expireAt = now }
            if now > rec.lastSeen { rec.lastSeen = now }
            if m.updatedAt > rec.manifestAt { rec.manifestAt = m.updatedAt }
            // 已成功联网校验，离线激活标记清除
            rec.offline = false
            rec.blocked = blocked
            rec.blockedReason = reason
            LicenseStore.shared.save(rec)
            LicenseReporter.reportAsync(record: rec, state: reportState(rec))
        } else if trialMin > 0 && !isKnownDevice(cards: cards, devices: devices, myCode: myCode) {
            // ---------------- 新用户免费试用：仅从未激活过的新设备首次联网自动领取一次 ----------------
            var nr = AuthRecord()
            nr.deviceCode = myCode
            nr.activatedAt = now
            nr.minutes = trialMin
            nr.expireAt = now + Int64(trialMin) * 60_000
            nr.trial = true
            nr.freeAccess = false
            nr.deviceGrant = false
            nr.lastSeen = now
            nr.manifestAt = m.updatedAt
            nr.offline = false
            nr.blocked = false
            nr.blockedReason = ""
            LicenseStore.shared.save(nr)
            LicenseReporter.reportAsync(record: nr, state: "trial")
        }
        return Self.evaluateStatus()
    }

    /// 该设备是否已知（清单设备表里出现过，或某张卡密的绑定设备就是它）
    private func isKnownDevice(cards: [String: Any]?, devices: [String: Any]?, myCode: String) -> Bool {
        if let devices, devices[myCode] != nil { return true }
        if let cards {
            for (_, v) in cards {
                if let c = v as? [String: Any] {
                    let bind = licenseString(c["bind"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if bind.uppercased() == myCode { return true }
                }
            }
        }
        return false
    }

    private func reportState(_ r: AuthRecord) -> String {
        if r.blocked { return "blocked" }
        let now = LicenseServerClock.now()
        if now >= r.expireAt { return "expired" }
        return "active"
    }

    // MARK: - 卡密激活 / 续期

    /// 卡密激活（连不上授权服务器时自动离线激活）；失败抛出带用户文案的 LicenseError
    func activate(rawCard: String) async throws -> LicenseStatus {
        let card = try AuthCard.parse(rawCard)
        let myCode = LicenseDeviceInfo.code()
        if !card.deviceCode.isEmpty && card.deviceCode != myCode {
            throw LicenseError("该卡密已绑定其他设备，换机请联系卖家解绑")
        }
        let old = LicenseStore.shared.load()
        // 优先联网激活（校准时间 + 校验是否已作废 / 已绑定 / 设备停用）；连不上时退回离线激活
        var m: LicenseManifest?
        var offline = false
        do {
            let fetched = try await LicenseAPI.fetchManifest()
            if let old, old.manifestAt > 0, fetched.updatedAt > 0, fetched.updatedAt < old.manifestAt {
                // 只拉到旧缓存清单：按连不上服务器处理，绝不能用旧清单把已作废的卡密放行
                offline = true
            } else {
                m = fetched
                lastSyncElapsed = LicenseServerClock.uptimeMs()
                LicenseServerClock.sync(offset: fetched.serverOffsetMs)
            }
        } catch let e as LicenseError {
            if !e.offlineOk { throw e }
            offline = true
        } catch {
            offline = true
        }
        let now = LicenseServerClock.now()

        var c: [String: Any]?
        var d: [String: Any]?
        var alreadyActivated = false
        if let m {
            let cards = m.payload["cards"] as? [String: Any]
            let devices = m.payload["devices"] as? [String: Any]
            c = cards?[card.cardId] as? [String: Any]
            if let c {
                if licenseBool(c["revoke"]) {
                    throw LicenseError("该卡密已作废，请联系卖家")
                }
                let bind = licenseString(c["bind"]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !bind.isEmpty && bind != myCode {
                    throw LicenseError("该卡密已绑定其他设备，换机请联系卖家解绑")
                }
                alreadyActivated = licenseInt64(c["exp"]) > 0 || licenseInt64(c["act"]) > 0
            }
            d = devices?[myCode] as? [String: Any]
            if let d, licenseBool(d["ban"]) {
                throw LicenseError("该设备已被停用，请联系卖家")
            }
        }

        if offline, let old, old.blocked, !old.cardId.isEmpty, old.cardId == card.cardId {
            // 联网确认过已被停用 / 作废的同一张卡密，离线重新激活不能解除锁定
            throw LicenseError(old.blockedReason.isEmpty ? "该卡密已作废，请联系卖家" : old.blockedReason)
        }
        if offline, let old, !old.cardId.isEmpty, old.cardId == card.cardId {
            // 同一张卡密不可重复激活（否则一张卡可以无限叠加时长）
            throw LicenseError("该卡密已在本机激活过，续费请购买新卡密")
        }

        var effMinutes = card.minutes
        var expire: Int64
        var activatedAt = now
        if let c, alreadyActivated {
            // 该卡密此前已激活过：不再重复叠加时长，只按云端的激活 / 到期时间恢复剩余授权
            let act = licenseInt64(c["act"])
            var cexp = licenseInt64(c["exp"])
            if cexp <= 0 && act > 0 { cexp = act + Int64(card.minutes) * 60_000 }
            if cexp <= now {
                throw LicenseError("该卡密已激活过且已到期，续费请购买新卡密")
            }
            expire = cexp
            if act > 0 { activatedAt = act }
            let cmin = licenseInt(c["min"])
            if cmin > 0 && cmin <= LicenseConfig.maxCardMinutes { effMinutes = cmin }
            if let old, !old.blocked, old.expireAt > expire {
                // 本机原本还有更长的授权：不因恢复旧卡密而缩短
                expire = old.expireAt
            }
        } else {
            var base = now
            if offline {
                // 离线激活防回拨：起算时间不早于卡密签发时间（签发时间受签名保护，无法伪造）
                let issuedMs = card.issuedSec * 1000
                if issuedMs > base { base = issuedMs }
            }
            if let old, !old.blocked, old.expireAt > base {
                // 续期不亏损：在尚未用完的剩余时长基础上顺延
                base = old.expireAt
            }
            if !offline, let c {
                // 后台调整过该卡密时长（未激活时的批量加减）：以清单里的 min 为准
                let cmin = licenseInt(c["min"])
                if cmin > 0 && cmin <= LicenseConfig.maxCardMinutes { effMinutes = cmin }
            }
            expire = base + Int64(effMinutes) * 60_000
            if !offline, let d {
                let dexp = licenseInt64(d["exp"])
                if dexp > expire { expire = dexp }
            }
            if !offline, let c {
                let cexp = licenseInt64(c["exp"])
                if cexp > expire { expire = cexp }
            }
        }

        var r = AuthRecord()
        r.cardId = card.cardId
        r.minutes = effMinutes
        r.deviceCode = myCode
        r.activatedAt = activatedAt
        r.expireAt = expire
        r.issuedSec = card.issuedSec
        r.deviceGrant = false
        r.trial = false
        r.freeAccess = false
        r.offline = offline
        r.lastSeen = now
        r.blocked = false
        r.blockedReason = ""
        r.cardRevoked = false
        r.manifestAt = max(old?.manifestAt ?? 0, m?.updatedAt ?? 0)
        LicenseStore.shared.save(r)
        LicenseReporter.reportAsync(record: r, state: reportState(r))
        status = Self.evaluateStatus()
        return status
    }

    // MARK: - 文案工具

    /// 剩余时长：>1 天「x 天 y 小时」，<1 天「x 小时 y 分」，<1 小时「x 分 y 秒」，<1 分「x 秒」
    static func formatRemain(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        let totalSec = clamped / 1000
        let days = totalSec / 86400
        let hours = (totalSec % 86400) / 3600
        let minutes = (totalSec % 3600) / 60
        let seconds = totalSec % 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        if minutes > 0 { return "\(minutes) 分 \(seconds) 秒" }
        return "\(seconds) 秒"
    }

    /// 到期时间 yyyy-MM-dd HH:mm
    static func formatExpire(_ ms: Int64) -> String {
        if ms <= 0 { return "-" }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }

    static func cardTypeName(_ minutes: Int) -> String {
        if minutes <= 0 { return "设备授权" }
        if minutes == 60 { return "试用 1 小时" }
        if minutes == 1440 { return "天卡（24 小时）" }
        if minutes == 10080 { return "周卡（7 天）" }
        if minutes == 43200 { return "月卡（30 天）" }
        if minutes < 60 { return "\(minutes) 分钟卡" }
        if minutes % 1440 == 0 { return "\(minutes / 1440) 天卡" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小时卡" }
        return "\(minutes) 分钟卡"
    }

    /// 设置页展示用一行摘要
    var summaryLine: String {
        if status.freeAccess { return "限时免费使用中（无需卡密）" }
        switch status.state {
        case .active:
            return "剩余 \(Self.formatRemain(status.remainMs)) · 到期 \(Self.formatExpire(status.expireAt))"
        case .expired:
            return "已到期（\(Self.formatExpire(status.expireAt))），请续期"
        case .revoked:
            return status.message.isEmpty ? "授权已停用" : status.message
        case .unactivated:
            return "未激活，请输入卡密"
        }
    }
}

import Foundation
import NetworkExtension
import SwiftUI
import UserNotifications

/// VPN 隧道保活管理（仅主 App 编译）：
/// 开启后安装一份 PacketTunnel 配置并启动扩展进程（参考工程 ios/CrossApp/BackgroundProbe.swift 实测流程）：
/// 从安装包 PlugIns/*.appex 读真实扩展 Bundle ID → loadAllFromPreferences 按 providerBundleIdentifier 精确匹配
/// → saveToPreferences → loadFromPreferences → startVPNTunnel()。
/// 扩展进程接管所有定时（大熊定时 / 石榴 0 元预约与试用 / 订单巡检 / 关键词提醒），主 App 被上划关闭后仍随 VPN 常驻运行。
@MainActor
@Observable
final class DXVPNTunnelManager {
    static let shared = DXVPNTunnelManager()
    static let fallbackProviderBundleIdentifier = "com.qianggou.zhushou.ios.tunnel"
    static let vpnDisabledAlertNotification = Notification.Name("dxVPNDisabledAlert")
    /// VPN 被外部关闭且用户未点通知、手动打开 App：已自动切换为音频保活，界面提示用户
    static let vpnSwitchedToAudioNotification = Notification.Name("dxVPNSwitchedToAudio")

    /// 运行时从实际安装的 .appex/Info.plist 读取真实 Bundle ID（全能签重签改写扩展 ID 后仍能对上）
    static let embeddedTunnelBundleID: String? = {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(atPath: plugins.path) else { return nil }
        for name in items where name.hasSuffix(".appex") {
            let infoPath = plugins.appendingPathComponent(name).appendingPathComponent("Info.plist").path
            guard let info = NSDictionary(contentsOfFile: infoPath) else { continue }
            let ext = info["NSExtension"] as? [String: Any]
            let point = ext?["NSExtensionPointIdentifier"] as? String
            if point == "com.apple.networkextension.packet-tunnel",
               let bid = info["CFBundleIdentifier"] as? String, !bid.isEmpty {
                return bid
            }
        }
        return nil
    }()

    var tunnelBundleID: String { Self.embeddedTunnelBundleID ?? Self.fallbackProviderBundleIdentifier }

    private(set) var status: NEVPNStatus = .invalid
    private(set) var busy = false
    var lastError: String = ""

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var lastTakeover = false
    private var hadConnected = false
    private var lastAlertAt: TimeInterval = 0
    /// 最近一次通过通知点击恢复 VPN 的时间：此时不自动切换音频保活
    private var notificationRecoveryAt: TimeInterval = 0
    private var pollTask: Task<Void, Never>?

    /// 隧道已连接 / 连接中 / 重连中 → 扩展正在接管
    var isTakeoverConnected: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    /// 安装包内是否包含隧道扩展（PlugIns 下存在 packet-tunnel 类型的 .appex）
    var isExtensionEmbedded: Bool { Self.embeddedTunnelBundleID != nil }

    var isEnabledInStore: Bool { DXStore.shared.vpnTunnelEnabled }

    var statusText: String {
        switch status {
        case .connected: return "运行中"
        case .connecting: return "连接中…"
        case .reasserting: return "重连中…"
        case .disconnecting: return "断开中…"
        case .disconnected: return "未连接"
        case .invalid: return "未开启"
        @unknown default: return "未知"
        }
    }

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatus()
                await self?.applyTunnelMode()
            }
        }
    }

    /// App 启动 / 回到前台时同步系统 VPN 配置状态
    func syncFromPreferences() async {
        guard !busy else { return }
        DXShared.migrateIfNeeded()
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            if let m = all.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelBundleID
            }) {
                manager = m
                status = m.connection.status
                if status == .connected { hadConnected = true }
            } else {
                manager = nil
                status = DXStore.shared.vpnTunnelEnabled ? .disconnected : .invalid
            }
        } catch {
            lastError = "读取 VPN 状态失败，请重试。"
        }
        refreshStatus()
        await applyTunnelMode()
        startPollIfNeeded()
    }

    /// 点击「VPN 通道已关闭」通知进入保活设置后调用：自动重新开启 VPN 通道定时任务，
    /// 状态由实际连接状态驱动（连接中 → 运行中；失败则开关跟随变回关闭）
    func reenableFromNotification() async {
        notificationRecoveryAt = Date().timeIntervalSince1970
        DXDeepLinkRouter.shared.clearKeepAlivePending()
        guard !busy else { return }
        await syncFromPreferences()
        if isTakeoverConnected {
            clearExternalClosePending()
            return
        }
        await DXKeepAlive.selectChannel(.vpn)
    }

    /// 清除「VPN 被外部关闭待提示」标记
    private func clearExternalClosePending() {
        guard DXStore.shared.vpnExternalClosePending else { return }
        DXStore.shared.vpnExternalClosePending = false
        DXStore.shared.save()
    }

    /// 手动打开 App / 回到前台时调用：若发现 VPN 是被外部原因关闭且用户没点通知，
    /// 自动切换为「低音量音频」保活，并让界面弹窗说明两种保活的差别。
    func handleExternalCloseOnForeground() async {
        await syncFromPreferences()
        guard DXStore.shared.vpnExternalClosePending else { return }
        if isTakeoverConnected {
            clearExternalClosePending()
            return
        }
        // 用户点了通知：交给设置页的 reenableFromNotification 恢复 VPN，不自动切音频
        if Date().timeIntervalSince1970 - notificationRecoveryAt < 15 { return }
        if DXDeepLinkRouter.shared.hasPendingKeepAlive { return }
        guard !busy else { return }
        DXStore.shared.vpnExternalClosePending = false
        DXStore.shared.vpnTunnelEnabled = false
        DXStore.shared.save()
        DXStore.shared.logSystem("保活", "VPN 通道被外部关闭且未点击通知，已自动切换为音频保活")
        await DXKeepAlive.selectChannel(.audio)
        NotificationCenter.default.post(name: Self.vpnSwitchedToAudioNotification, object: nil)
    }

    private func startPollIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self = self else { return }
                guard self.isEnabledInStore else { continue }
                let old = self.status
                self.refreshStatus()
                if self.status != old {
                    await self.applyTunnelMode()
                }
            }
        }
    }

    private func refreshStatus() {
        if let m = manager {
            status = m.connection.status
            if status == .connected {
                hadConnected = true
                lastError = ""
            }
        }
    }

    /// 严格按扩展 Bundle ID 精确匹配，绝不误用圈×等其他 App 的 VPN 配置
    private func findOrCreateManager() async throws -> NETunnelProviderManager {
        let bid = tunnelBundleID
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        if let m = all.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bid
        }) {
            manager = m
            return m
        }
        let m = NETunnelProviderManager()
        manager = m
        return m
    }

    /// 开关切换（保活设置页调用）
    func setEnabled(_ enabled: Bool) async {
        guard !busy else { return }
        busy = true
        lastError = ""
        defer { busy = false }
        if enabled {
            clearExternalClosePending()
            // 三选一兜底：开启 VPN 通道时先停掉音频 / 定位保活
            if DXStore.shared.audioKeepAliveEnabled || DXStore.shared.locationKeepAliveEnabled {
                DXKeepAlive.shared.setAudioEnabled(false)
                DXKeepAlive.shared.setLocationEnabled(false)
            }
            guard isExtensionEmbedded else {
                lastError = "当前安装包未包含后台隧道扩展，请使用完整版本安装包。"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                return
            }
            guard DXShared.isAppGroupAvailable else {
                lastError = "当前签名未包含后台隧道所需的共享权限（App Group），无法开启。请用支持该权限的证书重新签名安装，或改用音频 / 定位保活。"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启失败：缺少共享权限，请重新签名安装")
                DXStore.shared.logSystem("隧道", "诊断 | \(DXShared.signingDiagnostics()) | \(DXShared.groupProbeDiagnostics())")
                return
            }
            hadConnected = false
            DXStore.shared.vpnTunnelEnabled = true
            DXStore.shared.save()
            do {
                var m = try await findOrCreateManager()
                // 扩展只在 startTunnel 时读取配置：运行中改配置需先停止再启动
                let st = m.connection.status
                if st == .connected || st == .connecting || st == .reasserting {
                    DXStore.shared.logSystem("隧道", "VPN 通道已在运行，正在重新加载")
                    m.connection.stopVPNTunnel()
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                }
                try await prepareTunnelManager(m)
                manager = m
                status = m.connection.status
                var outcome = await startTunnelAndWait(m)

                // 开启不成功（系统未建立隧道 / 被其他 VPN 抢占）→ 自动重试一次
                if outcome == .failed && DXStore.shared.vpnTunnelEnabled {
                    DXStore.shared.logSystem("隧道", "VPN 通道首次启动未成功，正在自动重试一次…")
                    m.connection.stopVPNTunnel()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    do {
                        m = try await findOrCreateManager()
                        try await prepareTunnelManager(m)
                        manager = m
                        status = m.connection.status
                        outcome = await startTunnelAndWait(m)
                    } catch {
                        outcome = .failed
                    }
                }

                switch outcome {
                case .connected:
                    DXStore.shared.logSystem("隧道", "已开启 VPN 通道：定时任务由后台扩展接管，上划关闭主 App 后仍会继续运行")
                    diagnoseIfNeeded(mgr: m)
                case .connecting:
                    DXStore.shared.logSystem("隧道", "VPN 通道正在连接，稍后由后台扩展接管定时任务")
                    diagnoseIfNeeded(mgr: m)
                case .failed:
                    lastError = "VPN 通道未能启动：请关闭其他 VPN（iOS 同时只允许一条），或确认已允许 VPN 权限后重试。"
                    DXStore.shared.vpnTunnelEnabled = false
                    DXStore.shared.save()
                    DXStore.shared.logSystem("隧道", "⚠ VPN 通道首次启动失败，自动重试一次仍未成功；请关闭其他 VPN 或检查 VPN 权限")
                    status = .disconnected
                }
                pollStatusBriefly()
            } catch {
                lastError = "无法开启 VPN 通道，请确认已允许 VPN 权限后重试。"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启 VPN 通道失败，请检查 VPN 权限后重试")
                status = .disconnected
            }
        } else {
            clearExternalClosePending()
            do {
                let m = try await findOrCreateManager()
                m.isOnDemandEnabled = false
                m.onDemandRules = nil
                try? await m.saveToPreferences()
                m.connection.stopVPNTunnel()
            } catch {
                lastError = "关闭 VPN 通道失败，请稍后重试。"
            }
            DXStore.shared.vpnTunnelEnabled = false
            DXStore.shared.save()
            DXStore.shared.logSystem("隧道", "已关闭 VPN 通道，恢复主 App 本地定时")
            refreshStatus()
        }
        await applyTunnelMode()
    }

    private enum TunnelStartOutcome: Equatable {
        case connected
        case connecting
        case failed
    }

    /// 写入 Tunnel Provider 配置并保存 / 重新加载（扩展只在 startTunnel 时读取）
    private func prepareTunnelManager(_ m: NETunnelProviderManager) async throws {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = tunnelBundleID
        proto.serverAddress = "127.0.0.1"
        proto.providerConfiguration = ["role": "keepalive", "mode": "timedTasks", "version": 2]
        proto.disconnectOnSleep = false
        m.protocolConfiguration = proto
        m.localizedDescription = "抢购助手定时任务隧道"
        m.isEnabled = true
        m.isOnDemandEnabled = false
        m.onDemandRules = nil
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
    }

    /// 启动隧道并等待结果：快速断开 / 抛错视为失败（交由外层重试一次），超时仍在连接中视为启动中
    private func startTunnelAndWait(_ m: NETunnelProviderManager, timeout: TimeInterval = 3.5) async -> TunnelStartOutcome {
        do {
            try m.connection.startVPNTunnel()
        } catch {
            status = m.connection.status
            return .failed
        }
        status = m.connection.status
        let deadline = Date().addingTimeInterval(timeout)
        var disconnectedTicks = 0
        while Date() < deadline {
            if Task.isCancelled || !DXStore.shared.vpnTunnelEnabled { return .failed }
            let st = m.connection.status
            status = st
            switch st {
            case .connected:
                hadConnected = true
                return .connected
            case .disconnected, .invalid:
                disconnectedTicks += 1
                // startVPNTunnel 之后通常先进入 connecting；连续约 0.9 秒仍断开才判定启动失败
                if disconnectedTicks >= 3 { return .failed }
            case .connecting, .reasserting, .disconnecting:
                disconnectedTicks = 0
            @unknown default:
                disconnectedTicks = 0
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        status = m.connection.status
        if status == .connected {
            hadConnected = true
            return .connected
        }
        if status == .connecting || status == .reasserting { return .connecting }
        return .failed
    }

    /// 启动 4 秒后仍未连接 → 给用户可读的排查提示
    private func diagnoseIfNeeded(mgr: NETunnelProviderManager) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self = self, let current = self.manager, current === mgr else { return }
            self.refreshStatus()
            guard self.status != .connected else { return }
            // 仍在连接中给系统更多时间，不误报失败
            guard self.status == .disconnected || self.status == .invalid else { return }
            let msg = "VPN 通道未能启动：请关闭其他 VPN（iOS 同时只允许一条），或确认已允许 VPN 权限后重试。"
            self.lastError = msg
            DXStore.shared.logSystem("隧道", "⚠ " + msg)
        }
    }

    private func pollStatusBriefly() {
        Task { @MainActor [weak self] in
            for _ in 0..<20 {
                guard let self = self else { return }
                self.refreshStatus()
                if self.status == .connected || self.status == .disconnected { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            await self?.applyTunnelMode()
        }
    }

    /// 根据隧道状态切换「扩展接管 / 主 App 本地调度」
    func applyTunnelMode() async {
        let enabled = DXStore.shared.vpnTunnelEnabled
        let takeover = enabled && isTakeoverConnected
        DXTunnelMode.takeoverActive = takeover
        if isTakeoverConnected {
            if DXStore.shared.vpnExternalClosePending {
                DXStore.shared.vpnExternalClosePending = false
                DXStore.shared.save()
            }
        } else if enabled && !busy && (status == .disconnected || status == .invalid) {
            if hadConnected {
                notifyVPNDisabledIfNeeded()
            }
            // 通道实际未运行：记录「被外部关闭」待下次手动打开 App 时提示并切换音频保活；
            // 同时开关状态跟随实际状态变回关闭，避免显示开启但 VPN 实际断开
            DXStore.shared.vpnExternalClosePending = true
            DXStore.shared.vpnTunnelEnabled = false
            DXStore.shared.save()
            DXStore.shared.logSystem("隧道", "VPN 通道当前未运行，保活开关已同步为关闭")
        }
        if takeover != lastTakeover {
            lastTakeover = takeover
            DXScheduler.shared.tunnelModeChanged()
            SLScheduler.shared.tunnelModeChanged()
            DXKeywordAlerts.shared.tunnelModeChanged()
            DXStore.shared.logSystem("隧道", takeover
                ? "VPN 通道已接管定时任务（主 App 暂停本地等待任务）"
                : "VPN 通道未接管，主 App 恢复本地定时任务")
        }
    }

    /// VPN 模式下被系统关闭 / 被其他 VPN 抢占时：弹本地通知 + 页内提醒，并写一条可读日志
    private func notifyVPNDisabledIfNeeded() {
        let now = Date().timeIntervalSince1970
        guard now - lastAlertAt >= 30 else { return }
        lastAlertAt = now
        hadConnected = false
        DXStore.shared.logSystem("隧道", "⚠ VPN 通道已关闭，后台定时任务已停止，请重新开启或切换其他保活通道")
        NotificationCenter.default.post(name: Self.vpnDisabledAlertNotification, object: nil)

        DXNotifications.shared.notifyVPNDisabled()
    }
}

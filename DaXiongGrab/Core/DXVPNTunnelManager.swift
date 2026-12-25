import Foundation
import NetworkExtension
import SwiftUI

/// VPN 隧道保活管理（仅主 App 编译）：
/// 开启后安装一个「抢购助手定时任务隧道」PacketTunnel 配置并启动扩展进程，
/// 由扩展进程接管所有定时（大熊定时 / 石榴 0 元预约与试用 / 订单巡检 / 关键词提醒），
/// 主 App 被上划关闭后扩展仍随 VPN 常驻运行。
@MainActor
@Observable
final class DXVPNTunnelManager {
    static let shared = DXVPNTunnelManager()
    static let providerBundleIdentifier = "com.qianggou.zhushou.ios.tunnel"
    static let appGroupID = DXShared.appGroupID

    private(set) var status: NEVPNStatus = .invalid
    private(set) var busy = false
    var lastError: String = ""

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var lastTakeover = false
    private var pollTask: Task<Void, Never>?

    /// 隧道已连接 / 连接中 / 重连中 → 扩展正在接管
    var isTakeoverConnected: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    /// 安装包内是否包含隧道扩展（DaXiongGrabTunnel.appex）
    var isExtensionEmbedded: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("DaXiongGrabTunnel.appex").path)
    }

    var isEnabledInStore: Bool { DXStore.shared.vpnTunnelEnabled }

    var statusText: String {
        switch status {
        case .connected: return "运行中（扩展已接管定时）"
        case .connecting: return "连接中…"
        case .reasserting: return "重连中…"
        case .disconnecting: return "断开中…"
        case .disconnected: return "未连接"
        case .invalid: return "未配置"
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
        DXShared.migrateIfNeeded()
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            if let m = all.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleIdentifier }) {
                manager = m
                status = m.connection.status
            } else {
                manager = nil
                status = DXStore.shared.vpnTunnelEnabled ? .disconnected : .invalid
            }
        } catch {
            lastError = "读取 VPN 配置失败：\(error.localizedDescription)"
        }
        refreshStatus()
        await applyTunnelMode()
        startPollIfNeeded()
    }

    private func startPollIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self = self else { return }
                guard self.isEnabledInStore else { continue }
                // 系统设置里被手动断开时尝试恢复（开关仍开启的情况下）
                if self.status == .disconnected, let m = self.manager, m.isEnabled, m.isOnDemandEnabled {
                    // on-demand 会由系统重连；这里只刷新显示
                    self.refreshStatus()
                }
            }
        }
    }

    private func refreshStatus() {
        if let m = manager {
            status = m.connection.status
        }
    }

    private func findOrCreateManager() async throws -> NETunnelProviderManager {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        if let m = all.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleIdentifier }) {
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
            guard isExtensionEmbedded else {
                lastError = "当前安装包未包含 VPN 隧道扩展，无法开启"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                return
            }
            guard DXShared.isAppGroupAvailable else {
                lastError = "当前签名未包含 App Group 共享权限，隧道无法读取账号与任务，无法开启"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启失败：未获得 App Group 共享容器权限（需签名包含 group.com.qianggou.zhushou.ios）")
                return
            }
            do {
                let m = try await findOrCreateManager()
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = Self.providerBundleIdentifier
                proto.serverAddress = "127.0.0.1"
                proto.providerConfiguration = ["role": "keepalive", "mode": "timedTasks"]
                proto.disconnectOnSleep = false
                m.protocolConfiguration = proto
                m.localizedDescription = "抢购助手定时任务隧道"
                m.isEnabled = true
                m.isOnDemandEnabled = true
                m.onDemandRules = [NEOnDemandRuleConnect()]
                try await m.saveToPreferences()
                try await m.loadFromPreferences()
                manager = m
                status = m.connection.status
                DXStore.shared.vpnTunnelEnabled = true
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "已开启 VPN 隧道保活：由隧道扩展接管定时任务（上划关闭主 App 后仍继续执行）")
                try m.connection.startVPNTunnel()
                pollStatusBriefly()
            } catch {
                lastError = "开启失败：\(error.localizedDescription)"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启 VPN 隧道失败：\(error.localizedDescription)")
                status = .disconnected
            }
        } else {
            do {
                let m = try await findOrCreateManager()
                m.isOnDemandEnabled = false
                try? await m.saveToPreferences()
                m.connection.stopVPNTunnel()
            } catch {
                // 即使读取配置失败也把本地开关关掉
                lastError = "关闭失败：\(error.localizedDescription)"
            }
            DXStore.shared.vpnTunnelEnabled = false
            DXStore.shared.save()
            DXStore.shared.logSystem("隧道", "已关闭 VPN 隧道保活，恢复主 App 本地定时")
            refreshStatus()
        }
        await applyTunnelMode()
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
        let takeover = DXStore.shared.vpnTunnelEnabled && isTakeoverConnected
        if takeover != lastTakeover {
            lastTakeover = takeover
            DXScheduler.shared.tunnelModeChanged()
            SLScheduler.shared.tunnelModeChanged()
            DXKeywordAlerts.shared.tunnelModeChanged()
            DXStore.shared.logSystem("隧道", takeover
                ? "隧道已接管定时任务（主 App 暂停本地等待任务）"
                : "隧道未接管，主 App 恢复本地定时任务")
        }
    }
}

import Foundation
import NetworkExtension
import SwiftUI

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
            if let m = all.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelBundleID
            }) {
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
            if status == .connected { lastError = "" }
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

    private func logInstalledVPNs() async {
        let all = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        if all.isEmpty {
            DXStore.shared.logSystem("隧道", "系统 VPN 配置清单：（空）")
            return
        }
        let desc = all.map { m -> String in
            let bid = (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier ?? "系统内置"
            return "\(bid) [enabled=\(m.isEnabled), status=\(m.connection.status.rawValue)]"
        }.joined(separator: " | ")
        DXStore.shared.logSystem("隧道", "系统 VPN 配置清单：\(desc)")
    }

    /// 开关切换（保活设置页调用）
    func setEnabled(_ enabled: Bool) async {
        guard !busy else { return }
        busy = true
        lastError = ""
        defer { busy = false }
        if enabled {
            guard isExtensionEmbedded else {
                lastError = "当前安装包未包含 VPN 隧道扩展（PlugIns/DaXiongGrabTunnel.appex），无法开启"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                return
            }
            guard DXShared.isAppGroupAvailable else {
                lastError = "当前签名未包含证书授予的 App Group 共享权限，隧道无法读取账号与任务，无法开启"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启失败：App Group 不可用｜\(DXShared.logChannelDescription)｜\(DXShared.groupProbeDiagnostics())")
                return
            }
            DXStore.shared.vpnTunnelEnabled = true
            DXStore.shared.save()
            do {
                let m = try await findOrCreateManager()
                // 扩展只在 startTunnel 时读取配置：运行中改配置需先停止再启动
                let st = m.connection.status
                if st == .connected || st == .connecting || st == .reasserting {
                    DXStore.shared.logSystem("隧道", "隧道已在运行，先停止以让扩展重新加载配置")
                    m.connection.stopVPNTunnel()
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                }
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
                manager = m
                status = m.connection.status
                DXStore.shared.logSystem("隧道", "正在启用隧道常驻（扩展 \(tunnelBundleID)），保存配置成功")
                try m.connection.startVPNTunnel()
                DXStore.shared.logSystem("隧道", "已开启 VPN 隧道定时任务：由隧道扩展接管定时（上划关闭主 App 后仍继续执行）")
                diagnoseIfNeeded(mgr: m)
                pollStatusBriefly()
            } catch {
                lastError = "开启失败：\(error.localizedDescription)（检查证书是否同时给主 App 与 .appex 保留 packet-tunnel-provider / App Groups）"
                DXStore.shared.vpnTunnelEnabled = false
                DXStore.shared.save()
                DXStore.shared.logSystem("隧道", "⚠ 开启 VPN 隧道失败：\(error.localizedDescription)")
                status = .disconnected
                await logInstalledVPNs()
            }
        } else {
            do {
                let m = try await findOrCreateManager()
                m.isOnDemandEnabled = false
                m.onDemandRules = nil
                try? await m.saveToPreferences()
                m.connection.stopVPNTunnel()
            } catch {
                lastError = "关闭失败：\(error.localizedDescription)"
            }
            DXStore.shared.vpnTunnelEnabled = false
            DXStore.shared.save()
            DXStore.shared.logSystem("隧道", "已关闭 VPN 隧道定时任务，恢复主 App 本地定时")
            refreshStatus()
        }
        await applyTunnelMode()
    }

    /// 启动 4 秒后仍未连接 → 输出可定位的诊断信息
    private func diagnoseIfNeeded(mgr: NETunnelProviderManager) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self = self, let current = self.manager, current === mgr else { return }
            self.refreshStatus()
            guard self.status != .connected else { return }
            let msg = "启动 4 秒后隧道仍未连接（\(self.statusText)）｜检查：①是否同时开着圈×等其他 VPN（iOS 同时只允许一条）②全能签重签时主 App 与 .appex 是否都保留 packet-tunnel-provider 与 App Groups ③扩展是否启动即崩溃"
            self.lastError = msg
            DXStore.shared.logSystem("隧道", "⚠ " + msg)
            await self.logInstalledVPNs()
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
        let takeover = DXStore.shared.vpnTunnelEnabled && isTakeoverConnected
        DXTunnelMode.takeoverActive = takeover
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

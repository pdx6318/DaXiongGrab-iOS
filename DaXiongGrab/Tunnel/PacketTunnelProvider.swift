import Foundation
import NetworkExtension

/// VPN 隧道扩展入口：系统常驻的 PacketTunnel 进程，由主 App 通过 NETunnelProviderManager 启动。
/// 虚拟网卡只覆盖 10.8.0.0/30 私有网段，不设 DNS、不接管公网流量（参考工程实测配置），
/// 只利用 VPN 扩展的后台常驻能力运行定时抢购 / 巡检 / 关键词检测。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // 入口即写共享日志：即使后续隧道建立失败，也能确认扩展进程被系统拉起
        SharedLog.shared.append(.system, account: "隧道",
                                text: "VPN 通道启动中",
                                stamp: DXClock.shared.stamp())

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.8.0.2"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "10.8.0.0", subnetMask: "255.255.255.252")]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else {
                completionHandler(error)
                return
            }
            if let error = error {
                SharedLog.shared.append(.system, account: "隧道",
                                        text: "⚠ VPN 通道启动失败，请重试",
                                        stamp: DXClock.shared.stamp())
                completionHandler(error)
                return
            }
            SharedLog.shared.append(.system, account: "隧道",
                                    text: "VPN 通道已启动，后台定时任务开始运行",
                                    stamp: DXClock.shared.stamp())
            Task { @DXEngineActor in
                TunnelRuntime.shared.start()
            }
            self.pumpPackets()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // 主 App 被上划关闭后进程已不存在，VPN 被系统 / 其他 VPN 抢占关闭时只有扩展能发提醒。
        // 主 App 主动关闭前会先把共享状态里的 vpnTunnelEnabled 置为 false，据此区分「主动关闭」与「被关闭」。
        var externalClose = false
        if Self.shouldAlertOnStop(reason) {
            let stillEnabled = Self.readVPNSwitchFromSharedState()
            if stillEnabled {
                externalClose = true
                DXLocalNotifier.postVPNDisabled()
                SharedLog.shared.append(.system, account: "隧道",
                                        text: "⚠ VPN 通道已关闭，后台定时任务已停止，请重新开启或切换其他保活通道",
                                        stamp: DXClock.shared.stamp())
            }
        }
        TunnelTicker.shared.stop()
        Task { @DXEngineActor in
            TunnelRuntime.shared.stop(reason, markExternalClose: externalClose)
        }
        completionHandler()
    }

    private struct VPNStateSnapshot: Decodable {
        var vpnTunnelEnabled: Bool?
    }

    private static func readVPNSwitchFromSharedState() -> Bool {
        guard let data = DXShared.readData(DXShared.stateURL("dx_state.json")),
              let snap = try? JSONDecoder().decode(VPNStateSnapshot.self, from: data) else { return true }
        return snap.vpnTunnelEnabled ?? true
    }

    private static func shouldAlertOnStop(_ reason: NEProviderStopReason) -> Bool {
        switch reason {
        case .sleep, .idleTimeout:
            return false
        case .userInitiated, .none, .providerFailed, .authenticationCanceled,
             .configurationFailed, .noNetworkAvailable:
            return true
        @unknown default:
            return true
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        Task { @DXEngineActor in
            TunnelRuntime.shared.reconcileNow()
        }
        completionHandler?(Data("ok".utf8))
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    /// 隧道不接管路由，正常情况下无数据包；保留读取循环避免系统认为隧道失活
    private func pumpPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self else { return }
            if !packets.isEmpty {
                self.packetFlow.writePackets(packets, withProtocols: protocols)
            }
            self.pumpPackets()
        }
    }
}

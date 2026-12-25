import Foundation
import NetworkExtension

/// VPN 隧道扩展入口：系统常驻的 PacketTunnel 进程，由主 App 通过 NETunnelProviderManager 启动。
/// 不接管任何真实流量（不添加默认路由），只利用 VPN 扩展的后台常驻能力运行定时抢购 / 巡检 / 关键词检测。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        SharedLog.shared.append(.system, account: "隧道", text: "PacketTunnel 扩展进程启动，准备加载共享任务引擎…", stamp: DXClock.shared.stamp())
        // 仅建立本地虚拟网卡，不接管系统流量（不添加包含路由，默认路由走直连）
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.255.255.254"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        setTunnelNetworkSettings(settings) { error in
            Task { @MainActor in
                if let error = error {
                    SharedLog.shared.append(.system, account: "隧道", text: "⚠ 设置虚拟网卡失败：\(error.localizedDescription)", stamp: DXClock.shared.stamp())
                }
                TunnelRuntime.shared.start()
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            TunnelRuntime.shared.stop(reason: reason)
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        Task { @MainActor in
            TunnelRuntime.shared.reconcileNow()
            completionHandler?(Data("ok".utf8))
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wakeup() {
        Task { @MainActor in
            TunnelRuntime.shared.reconcileNow()
        }
    }
}

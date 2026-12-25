import Foundation

/// 扩展进程专用的保活 / 后台刷新占位实现：
/// 复用 DXScheduler / SLScheduler 等核心调度代码时，扩展里不需要（也不允许）音频、定位、BGTask 保活。
@DXEngineActor
final class DXKeepAlive {
    static let shared = DXKeepAlive()
    private(set) var isActive = false
    var channelSummary: String { "VPN 隧道扩展运行中" }
    func start() { isActive = true }
    func stop() { isActive = false }
    func ensureRunning() {}
    func reassertAfterBackground() {}
    func requestPermissions() {}
}

@DXEngineActor
final class DXBackgroundRefresh {
    static let shared = DXBackgroundRefresh()
    static let identifier = "com.qianggou.zhushou.ios.refresh"
    func register() {}
    func scheduleIfNeeded(force: Bool = false) {}
}

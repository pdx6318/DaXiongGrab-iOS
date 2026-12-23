import SwiftUI

@main
struct DaXiongGrabApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            // 授权闸门：未激活 / 已到期 / 已停用时显示激活页；激活后进入主界面
            LicenseRootView()
        }
    }
}

import SwiftUI

@main
struct DaXiongGrabApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .onAppear {
                    DXScheduler.shared.bootstrap()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                Task { @MainActor in
                    DXScheduler.shared.bootstrap()
                    DXStore.shared.pruneExpiredGrabLimits()
                    await DXKeywordAlerts.shared.checkIfDue()
                    await SLScheduler.shared.checkIfDue()
                    DXStore.shared.save()
                    SLStore.shared.save()
                }
            case .background:
                DXStore.shared.save()
                SLStore.shared.save()
            default:
                break
            }
        }
    }
}

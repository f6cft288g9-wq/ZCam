import SwiftUI

@main
struct ZCamPhoneApp: App {
    @StateObject private var controller = PhoneController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            PhoneView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
                .statusBarHidden(controller.dimmed)
                .persistentSystemOverlays(controller.dimmed ? .hidden : .automatic)
                .onAppear { controller.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: controller.appBecameActive()
            case .inactive, .background: controller.appWillResignActive()
            @unknown default: break
            }
        }
    }
}

import SwiftUI

/// The Apple TV, iPhone and iPad app: one model and the same screens, with the few differences
/// between a TV and a touch screen kept next to the code they change.
@main
struct MysticApp: App {
    @State private var model=AppModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup { RootView(model:model) }
            .onChange(of:scenePhase) { _,phase in
                switch phase {
                case .active: model.scene("active")
                case .inactive: model.scene("inactive")
                case .background: model.scene("in the background")
                @unknown default: break
                }
            }
    }
}

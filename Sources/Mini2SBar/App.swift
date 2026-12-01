import SwiftUI

@main
struct Mini2SBarApp: App {
    @ObservedObject private var model = AppModel.shared

    init() {
        AppModel.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            Image(nsImage: MenuBarIcon.image(dimmed: model.device == .disconnected,
                                             busy: model.phase == .running))
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
        }
    }
}

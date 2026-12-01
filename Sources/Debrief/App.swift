import SwiftUI

@main
struct DebriefApp: App {
    @ObservedObject private var model = AppModel.shared

    init() {
        AppModel.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            Image(nsImage: MenuBarIcon.image(dimmed: model.device == .disconnected,
                                             busyFrame: model.phase == .running ? model.iconFrame : nil))
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

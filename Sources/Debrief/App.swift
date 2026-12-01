import SwiftUI

@main
struct DebriefApp: App {
    @ObservedObject private var model = AppModel.shared

    init() {
        AppModel.shared.start()
    }

    var body: some Scene {
        // 截图、自动跑流程这类调试运行不放菜单栏图标，免得和正在用的那份并排出现两个
        MenuBarExtra(isInserted: .constant(!AppModel.isHeadless)) {
            PanelView(model: model)
                .background(PanelTopPin())  // 面板变高变矮时，顶边保持贴着菜单栏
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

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
                .background(PanelTopPin(onShow: { model.panelOpened() }))  // 面板变高变矮时，顶边保持贴着菜单栏
        } label: {
            MenuBarLabel(dimmed: model.device == .disconnected)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

/// 菜单栏图标。动画帧只在这里订阅，不会牵动面板重绘。
struct MenuBarLabel: View {
    let dimmed: Bool
    @ObservedObject private var animator = IconAnimator.shared

    var body: some View {
        Image(nsImage: MenuBarIcon.image(dimmed: dimmed, busyFrame: animator.running ? animator.frame : nil))
            .accessibilityLabel(animator.running ? "Debrief，正在处理录音" : "Debrief")
    }
}

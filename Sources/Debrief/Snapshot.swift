import AppKit
import SwiftUI

/// 调试用：`Debrief --snapshot <目录>` 把各个界面状态渲染成 PNG（不需要屏幕录制权限）。
@MainActor
enum Snapshot {
    static var directory: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func fakeGroups() -> [RecordingGroup] {
        func wave(_ seed: Int) -> String {
            (0..<24).map { i in String(format: "%.2f", 0.2 + 0.8 * abs(sin(Double(i * (seed + 3)) * 0.47 + Double(seed)))) }
                .joined(separator: ",")
        }
        let json = """
        [{"id":"a","start":"\(day(0))T14:56:58","duration":2912,"duration_text":"48分32秒","segments":[{"name":"1","duration":1500},{"name":"2","duration":1412}],"peaks":[\(wave(1))],"job":null},
         {"id":"b","start":"\(day(0))T10:02:11","duration":4380,"duration_text":"1小时13分","segments":[{"name":"1","duration":4380}],"peaks":[\(wave(2))],"job":null},
         {"id":"c","start":"\(day(-1))T16:30:05","duration":1560,"duration_text":"26分0秒","segments":[{"name":"1","duration":1560}],"peaks":[\(wave(4))],
          "job":{"status":"done","title":"周会纪要","doc_url":"https://example.com","minute_url":"https://example.com","error":null,
                 "docs":{"meeting":{"template":"meeting","name":"会议纪要","title":"周会纪要","doc_url":"https://example.com"}}}}]
        """
        return (try? JSONDecoder().decode([RecordingGroup].self, from: Data(json.utf8))) ?? []
    }

    private static func day(_ offset: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Calendar.current.date(byAdding: .day, value: offset, to: Date())!)
    }

    static func run(model: AppModel, dir: String) async {
        try? await Task.sleep(for: .seconds(1))
        let real = model.groups
        let realDevice = model.device
        let realScenarios = model.scenarios  // 截图会改选项，结束前还原，避免影响正式使用时记住的选择

        // 1 真实数据
        await both(model, "1-idle", dir)

        // 2 多段录音 + 两个场景都选
        model.groups = fakeGroups()
        model.selected = ["a", "b"]
        model.scenarios = ["meeting", "customer"]
        model.device = .connected(newCount: 3, total: 3)
        await both(model, "2-multi", dir)

        // 3 处理中
        model.phase = .running
        model.runningTitle = model.groups.first?.title ?? ""
        model.queueText = "1 / 2"
        model.stages = [
            StageRow(id: "merge", name: "合并片段", status: .done),
            StageRow(id: "upload", name: "上传到飞书", status: .done),
            StageRow(id: "transcribe", name: "妙记转写", status: .done),
            StageRow(id: "doc:meeting", name: "生成会议纪要", status: .running, detail: "Codex 整理中"),
            StageRow(id: "doc:requirements", name: "生成需求清单"),
        ]
        await both(model, "3-running", dir)

        // 4 完成
        model.phase = .finished
        model.minuteURL = "https://example.com"
        model.results = [
            RunResult(groupTitle: "今天 14:56", kind: "会议纪要", title: "2026-12-01 会议纪要｜排产看板评审", docURL: "https://example.com"),
            RunResult(groupTitle: "今天 14:56", kind: "需求清单", title: "2026-12-01 客户现场需求｜工单报工流程", docURL: "https://example.com"),
        ]
        await both(model, "4-finished", dir)

        // 5 失败
        model.phase = .failed
        model.stages[3].status = .failed
        model.errorText = "Codex 处理失败：The 'gpt-6.2-sol' model is not supported when using Codex with a ChatGPT account."
        await both(model, "5-failed", dir)

        // 6 空状态
        model.phase = .idle
        model.groups = []
        model.device = .disconnected
        await both(model, "6-empty", dir)

        model.groups = real
        model.device = realDevice
        model.scenarios = realScenarios
        await shot(SettingsView().background(Color(nsColor: .windowBackgroundColor)), "7-settings", dir, dark: false, framed: false)
        exit(0)
    }

    private static func both(_ model: AppModel, _ name: String, _ dir: String) async {
        await shot(PanelView(model: model), name + "-light", dir, dark: false, framed: true)
        await shot(PanelView(model: model), name + "-dark", dir, dark: true, framed: true)
    }

    /// framed：模拟菜单栏弹出面板的圆角和投影，方便看整体效果
    private static func shot<V: View>(_ view: V, _ name: String, _ dir: String, dark: Bool, framed: Bool) async {
        let content: AnyView = framed
            ? AnyView(view
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0.5 : 0.18), radius: 18, y: 8)
                .padding(28)
                .background(dark ? Color(hex: 0x0E0E10) : Color(hex: 0xDCDDE3)))
            : AnyView(view)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -3000, y: -3000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        window.orderOut(nil)
    }
}

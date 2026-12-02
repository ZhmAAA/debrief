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

    private static func day(_ offset: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Calendar.current.date(byAdding: .day, value: offset, to: Date())!)
    }

    private static func fakeGroups(newDone: Bool) -> [RecordingGroup] {
        let doneJob = { (opened: Bool, docs: String) in
            """
            {"status":"done","title":"t","doc_url":"https://example.com","minute_url":"https://example.com","error":null,"opened":\(opened),"finished":null,"docs":{\(docs)}}
            """
        }
        let meeting = #""meeting":{"template":"meeting","name":"会议纪要","title":"2026-12-01 会议纪要｜排产看板评审","doc_url":"https://example.com"}"#
        let req = #""requirements":{"template":"requirements","name":"需求清单","title":"2026-12-01 客户现场需求｜工单报工流程","doc_url":"https://example.com"}"#
        let a = newDone ? doneJob(false, meeting + "," + req) : "null"
        let json = """
        [{"id":"a","start":"\(day(0))T14:56:58","duration":2880,"duration_text":"48 分钟","segments":[{"name":"1","duration":1500},{"name":"2","duration":1380}],"job":\(a)},
         {"id":"b","start":"\(day(0))T10:02:11","duration":4380,"duration_text":"1 小时 13 分","segments":[{"name":"1","duration":4380}],"job":\(newDone ? doneJob(false, meeting + "," + req) : "null")},
         {"id":"f","start":"\(day(0))T09:10:00","duration":720,"duration_text":"12 分钟","segments":[{"name":"1","duration":720}],"job":{"status":"failed","title":null,"doc_url":null,"minute_url":null,"error":"x","docs":null,"opened":null,"finished":null}},
         {"id":"c","start":"\(day(-1))T16:30:05","duration":1560,"duration_text":"26 分钟","segments":[{"name":"1","duration":1560}],"job":\(doneJob(true, meeting))},
         {"id":"d","start":"\(day(-20))T11:20:05","duration":2280,"duration_text":"38 分钟","segments":[{"name":"1","duration":2280}],"job":\(doneJob(true, meeting))}]
        """
        do { return try JSONDecoder().decode([RecordingGroup].self, from: Data(json.utf8)) }
        catch { print("fake decode:", error); return [] }
    }

    private static func fakeStats() -> Stats {
        var perDay: [String: Double] = [:]
        var seed: UInt64 = 7
        func rand() -> Double { seed = (seed &* 6364136223846793005 &+ 1442695040888963407); return Double(seed >> 33) / Double(1 << 31) }
        for i in 0..<182 {
            let d = Calendar.current.date(byAdding: .day, value: -i, to: Date())!
            let wd = Calendar.current.component(.weekday, from: d)
            let chance = (wd == 1 || wd == 7) ? 0.1 : 0.3 + 0.5 * Double(182 - i) / 182
            if rand() < chance { perDay[day(-i)] = 10 + rand() * 150 }
        }
        return Stats(since: day(-181), days: 182, first_use: "2026-06-08", meetings: 108, hours: 71, active_days: 63,
                     avg_minutes: 39, month_meetings: 14, docs: 137, streak_longest: 9, streak_current: 3,
                     per_day: perDay,
                     scenes: [SceneCount(id: "meeting", name: "会议纪要", count: 71),
                              SceneCount(id: "requirements", name: "客户现场", count: 33),
                              SceneCount(id: "interview", name: "访谈记录", count: 21),
                              SceneCount(id: "verbatim", name: "逐字稿整理", count: 12)],
                     top_weekday: 1, longest: .init(duration_text: "2 小时 14 分", start: "2026-10-21T09:00:00"),
                     busiest: .init(date: "2026-10-21", count: 5), codex_runs: 124, requirements: 86)
    }

    /// 假的订阅用量：days 天后的 hour:29 重置
    private static func fakeUsage(_ service: String, _ used: Double, credits: Bool = false, reached: Bool = false,
                                  days: Int = 0, hour: Int = 19) -> ServiceUsage {
        let day = Calendar.current.date(byAdding: .day, value: days, to: Date())!
        let reset = Calendar.current.date(bySettingHour: hour, minute: 29, second: 0, of: day)!
        return ServiceUsage(ok: true, service: service, used_percent: used, window_minutes: 10080,
                            resets_at: reset.timeIntervalSince1970, has_credits: credits, unlimited: false,
                            credits_balance: credits ? "44917.954" : nil, plan: nil,
                            reached: reached ? "primary" : nil, usage_allowed: true)
    }

    static func run(model: AppModel, dir: String) async {
        try? await Task.sleep(for: .seconds(1))
        // --real：只按当前真实数据渲染面板（设备、录音、场景都不造假）
        if CommandLine.arguments.contains("--real") {
            try? await Task.sleep(for: .seconds(2)) // 等电量/蓝牙名读完
            await both(PanelView(model: model), "real", dir)
            exit(0)
        }
        let realGroups = model.groups, realDevice = model.device, realScenes = model.scenes

        model.deviceName = "DJI Mic Mini 2S"
        model.device = .connected(newCount: 2, total: 5)
        model.groups = fakeGroups(newDone: false)
        model.selected = ["a", "b"]
        model.scenes = ["meeting", "requirements"]
        model.usage = ["codex": fakeUsage("codex", 62, credits: true), "cursor": fakeUsage("cursor", 0.43, days: 5, hour: 18)]
        await both(PanelView(model: model), "1-idle", dir)

        // 用量：快用完 / 用完了在花积分 / 用完了整理会失败
        let realEngine = model.engine
        model.engine = "codex"
        model.usage = ["codex": fakeUsage("codex", 100, credits: true, reached: true), "cursor": fakeUsage("cursor", 93, days: 5, hour: 18)]
        await both(PanelView(model: model), "1e-usage-low", dir)
        model.usage = ["codex": fakeUsage("codex", 100, reached: true), "cursor": fakeUsage("cursor", 30, days: 5, hour: 18)]
        await shot(PanelView(model: model), "1f-usage-out", dir, dark: false)
        model.engine = realEngine
        model.usage = ["codex": fakeUsage("codex", 95, credits: true), "cursor": fakeUsage("cursor", 0.43, days: 5, hour: 18)]

        model.showOlder = true
        await shot(PanelView(model: model), "1b-idle-older", dir, dark: false)
        model.showOlder = false

        model.lastHidden = model.groups.first { $0.id == "f" }
        await shot(PanelView(model: model), "1c-hidden-undo", dir, dark: false)
        model.lastHidden = nil

        // 首次使用：开机启动引导 + 缺依赖提示
        let realHealth = model.health
        model.showLoginPrompt = true
        model.health = Health(ok: false, items: [
            HealthItem(id: "lark", name: "飞书登录", ok: false, detail: "未登录或登录已过期",
                       fix: "在终端运行 lark-cli auth login 重新登录", required: true),
            HealthItem(id: "codex", name: "Codex 登录", ok: true, detail: "已登录", fix: "", required: true),
        ])
        await shot(PanelView(model: model), "1d-setup", dir, dark: false)
        await shot(ServicesView(model: model).frame(width: 560, height: 760), "8b-services-auto", dir,
                   dark: false, framed: false)
        model.showLoginPrompt = false
        model.health = realHealth

        model.phase = .running
        model.runningGroup = model.groups.first
        model.nextGroup = model.groups[1]
        model.queueIndex = 1; model.queueTotal = 2
        model.stages = [
            StageRow(id: "merge", name: "合并片段", status: .done),
            StageRow(id: "upload", name: "上传到飞书", status: .done),
            StageRow(id: "transcribe", name: "妙记转写", status: .done),
            StageRow(id: "doc:meeting", name: "生成会议纪要", status: .running, detail: "Codex 整理中"),
            StageRow(id: "doc:requirements", name: "生成需求清单", detail: "客户现场"),
        ]
        await both(PanelView(model: model), "2-running", dir)

        model.phase = .failed
        model.stages[3].status = .failed
        model.batchFailures = [
            BatchFailure(group: model.groups[0], message: "Codex 处理失败：模型暂时不可用，请稍后重试。",
                         silent: false, stages: model.stages),
            BatchFailure(group: model.groups[2], message: "没有识别到说话内容。", silent: true, stages: []),
        ]
        model.batchDone = 1
        model.errorText = "Codex 处理失败：模型暂时不可用，请稍后重试。\n另有 1 场没处理完。\n其余 1 场已生成文档。"
        await shot(PanelView(model: model), "3-failed", dir, dark: false)

        model.batchFailures = [BatchFailure(group: model.groups[2], message: "", silent: true, stages: [])]
        model.batchDone = 0
        model.errorText = "没有识别到说话内容，录音可能是静音或离麦克风太远，没有生成文档。"
        await shot(PanelView(model: model), "3b-silent", dir, dark: false)
        model.batchFailures = []

        model.phase = .idle
        model.groups = fakeGroups(newDone: true)
        model.selected = []
        await both(PanelView(model: model), "4-done", dir)

        model.device = .disconnected
        await shot(PanelView(model: model), "5-unplugged", dir, dark: false)

        model.groups = []
        await shot(PanelView(model: model), "5b-empty", dir, dark: false)

        model.stats = fakeStats()
        await both(UsageView(model: model).frame(width: 560), "6-usage", dir, framed: false)
        await shot(TemplatesView(model: model).frame(width: 560, height: 380), "7-templates", dir, dark: false, framed: false)
        model.account = AccountInfo(ok: true, name: "示例用户", avatar: nil, error: nil)
        await both(ServicesView(model: model).frame(width: 560, height: 1240), "8-services", dir, framed: false)
        if let t = model.templates.first(where: { $0.id == "requirements" }) {
            model.edit(t)
            await shot(TemplateEditorView(model: model, editor: TemplateEditorState(model.editing!)),
                       "9-editor", dir, dark: false, framed: false)
        }
        await shot(MenuBarIconPreview(), "10-menubar-icons", dir, dark: false, framed: false)

        model.groups = realGroups; model.device = realDevice; model.scenes = realScenes
        exit(0)
    }

    private static func both<V: View>(_ v: V, _ name: String, _ dir: String, framed: Bool = true) async {
        await shot(v, name + "-light", dir, dark: false, framed: framed)
        await shot(v, name + "-dark", dir, dark: true, framed: framed)
    }

    /// framed：模拟菜单栏弹出面板的毛玻璃圆角
    private static func shot<V: View>(_ view: V, _ name: String, _ dir: String, dark: Bool, framed: Bool = true) async {
        let content: AnyView = framed
            ? AnyView(view
                .background(VisualEffect().clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .padding(24)
                .background(LinearGradient(colors: dark
                    ? [Color(red: 0.09, green: 0.13, blue: 0.20), Color(red: 0.26, green: 0.20, blue: 0.29)]
                    : [Color(red: 0.56, green: 0.70, blue: 0.83), Color(red: 0.89, green: 0.82, blue: 0.76)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)))
            : AnyView(view.background(Color(nsColor: .windowBackgroundColor)))
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -3000, y: -3000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        window.orderOut(nil)
    }
}

private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26, *) {
            let g = NSGlassEffectView()
            g.cornerRadius = 12
            return g
        }
        let v = NSVisualEffectView()
        v.material = .popover
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct MenuBarIconPreview: View {
    var body: some View {
        HStack(spacing: 18) {
            ForEach(0..<4) { i in
                Image(nsImage: MenuBarIcon.image(dimmed: i == 0, busyFrame: i >= 2 ? i * 2 : nil))
                    .renderingMode(.template).foregroundStyle(.primary)
                    .scaleEffect(2.5).frame(width: 60, height: 44)
            }
        }
        .padding(20)
    }
}

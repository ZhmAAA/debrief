import ServiceManagement
import SwiftUI

// 设置窗口：三个分页——使用情况、模板、服务（飞书、用量、Codex、Cursor、本地）。

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            UsageView(model: model)
                .tabItem { Label("使用情况", systemImage: "chart.bar") }
            TemplatesView(model: model)
                .tabItem { Label("模板", systemImage: "doc.text") }
            ServicesView(model: model)
                .tabItem { Label("服务", systemImage: "point.3.connected.trianglepath.dotted") }
        }
        .frame(width: 560)
        .sheet(item: $model.editing) { draft in
            TemplateEditorView(model: model, editor: TemplateEditorState(draft))
        }
    }
}

// MARK: - 使用情况

struct UsageView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            if let s = model.stats {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline(s)).font(.title2.weight(.bold))
                        if let first = s.first_use {
                            Text("从 \(chineseDate(first)) 第一次使用 Debrief 算起")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    HStack(spacing: 0) {
                        StatCell(label: "使用天数", value: "\(s.active_days)", unit: "天")
                        Divider()
                        StatCell(label: "平均每场", value: s.avg_minutes < 1 && s.meetings > 0 ? "<1" : "\(s.avg_minutes)", unit: "分钟")
                        Divider()
                        StatCell(label: "本月会议", value: "\(s.month_meetings)", unit: "场")
                        Divider()
                        StatCell(label: "生成文档", value: "\(s.docs)", unit: "篇")
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    Heatmap(perDay: s.per_day).padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        if let w = s.top_weekday {
                            Text("周\(["一", "二", "三", "四", "五", "六", "日"][w])会最多")
                        }
                        Spacer()
                        HStack(spacing: 3) {
                            Text("少")
                            ForEach(0..<5) { l in
                                RoundedRectangle(cornerRadius: 2.5).fill(Heatmap.color(l)).frame(width: 10, height: 10)
                            }
                            Text("多")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } header: {
                    HStack {
                        Text("每天的录音")
                        Spacer()
                        Text("最长连续 \(s.streak_longest) 天 · 当前连续 \(s.streak_current) 天")
                            .font(.caption).foregroundStyle(.secondary).fontWeight(.regular)
                    }
                }

                Section("场景分布") { SceneDistribution(scenes: s.scenes) }

                Section("之最") {
                    LabeledContent("最长一场", value: s.longest?.duration_text ?? "—")
                    LabeledContent("最忙的一天", value: s.busiest.map { "\(chineseDate($0.date, year: false)) · \($0.count) 场" } ?? "—")
                    LabeledContent("Codex 整理", value: "\(s.codex_runs) 次")
                    LabeledContent("梳理出的需求", value: "\(s.requirements) 条")
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 660)
        .task { await model.loadStats() }
    }

    private func headline(_ s: Stats) -> String {
        let length: String
        if s.hours < 1 {
            length = "\(max(1, Int((s.hours * 60).rounded()))) 分钟"
        } else {
            length = (s.hours >= 10 ? String(format: "%.0f", s.hours) : String(format: "%.1f", s.hours)) + " 小时"
        }
        return "这半年，你参加了 \(s.meetings) 场会议，共 \(length)"
    }

    private func chineseDate(_ iso: String, year: Bool = true) -> String {
        let p = iso.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return iso }
        return year ? "\(p[0]) 年 \(p[1]) 月 \(p[2]) 日" : "\(p[1]) 月 \(p[2]) 日"
    }
}

struct StatCell: View {
    let label: String
    let value: String
    let unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            (Text(value).font(.system(size: 22, weight: .bold).monospacedDigit())
                + Text(" \(unit)").font(.callout).foregroundColor(.secondary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
    }
}

/// GitHub 风格：最近 26 周，每天一格，颜色越深当天录得越多
struct Heatmap: View {
    let perDay: [String: Double]
    private let weeks = 26
    private let cell: CGFloat = 11
    private let gap: CGFloat = 3

    /// 跟随系统强调色的深浅四档，空白格用系统层级填充
    static func color(_ level: Int) -> AnyShapeStyle {
        switch level {
        case 1: return AnyShapeStyle(Color.accentColor.opacity(0.3))
        case 2: return AnyShapeStyle(Color.accentColor.opacity(0.55))
        case 3: return AnyShapeStyle(Color.accentColor.opacity(0.8))
        case 4: return AnyShapeStyle(Color.accentColor)
        default: return AnyShapeStyle(.quaternary)
        }
    }

    private static func level(_ minutes: Double) -> Int {
        switch minutes {
        case ..<0.01: return 0
        case ..<20: return 1
        case ..<60: return 2
        case ..<120: return 3
        default: return 4
        }
    }

    var body: some View {
        let cal = Calendar(identifier: .iso8601)
        let today = cal.startOfDay(for: Date())
        let weekday = (cal.component(.weekday, from: today) + 5) % 7 // 周一 = 0
        let thisMonday = cal.date(byAdding: .day, value: -weekday, to: today)!
        let firstMonday = cal.date(byAdding: .weekOfYear, value: -(weeks - 1), to: thisMonday)!
        let f: DateFormatter = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
        }()
        let columns: [[(Date, Bool)]] = (0..<weeks).map { w in
            (0..<7).map { d in
                let day = cal.date(byAdding: .day, value: w * 7 + d, to: firstMonday)!
                return (day, day > today)
            }
        }
        // 月份标签放在当月第一个出现的那一列上
        let monthLabels: [(Int, String)] = columns.enumerated().compactMap { i, col in
            let m = cal.component(.month, from: col[0].0)
            let prev = i > 0 ? cal.component(.month, from: columns[i - 1][0].0) : -1
            return m != prev ? (i, "\(m)月") : nil
        }

        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 15)
                ForEach(0..<7) { d in
                    Text(["一", "", "三", "", "五", "", "日"][d]).font(.system(size: 9)).foregroundStyle(.secondary)
                        .frame(height: cell + gap, alignment: .center)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(height: 11)
                    ForEach(monthLabels, id: \.0) { i, label in
                        Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
                            .offset(x: CGFloat(i) * (cell + gap))
                    }
                }
                HStack(spacing: gap) {
                    ForEach(0..<weeks, id: \.self) { w in
                        VStack(spacing: gap) {
                            ForEach(0..<7, id: \.self) { d in
                                let (day, future) = columns[w][d]
                                RoundedRectangle(cornerRadius: 2.5)
                                    .fill(future ? AnyShapeStyle(Color.clear) : Self.color(Self.level(perDay[f.string(from: day)] ?? 0)))
                                    .frame(width: cell, height: cell)
                                    .help(future ? "" : "\(f.string(from: day))：\(Int((perDay[f.string(from: day)] ?? 0).rounded())) 分钟")
                            }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("最近 26 周每天的录音时长热力图")
    }
}

struct SceneDistribution: View {
    let scenes: [SceneCount]
    private static let palette: [Color] = [.blue, .orange, .teal, .gray, .purple]

    var body: some View {
        let total = max(1, scenes.reduce(0) { $0 + $1.count })
        if scenes.isEmpty {
            Text("还没有生成过文档").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(Array(scenes.enumerated()), id: \.offset) { i, s in
                            Rectangle().fill(Self.palette[i % Self.palette.count])
                                .frame(width: max(2, (geo.size.width - CGFloat(scenes.count - 1) * 2) * CGFloat(s.count) / CGFloat(total)))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(Capsule())
                HStack(spacing: 16) {
                    ForEach(Array(scenes.enumerated()), id: \.offset) { i, s in
                        HStack(spacing: 5) {
                            Circle().fill(Self.palette[i % Self.palette.count]).frame(width: 7, height: 7)
                            Text(s.name)
                            Text("\(Int((Double(s.count) / Double(total) * 100).rounded()))%").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.caption)
            }
            .padding(.vertical, 4)
        }
    }
}

// MARK: - 模板

struct TemplatesView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(model.templates) { t in TemplateRow(model: model, template: t) }
                Button { model.newTemplate() } label: {
                    Label("新建模板", systemImage: "plus")
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
            } header: {
                HStack {
                    Text("模板")
                    Spacer()
                    Text("打开的模板会出现在面板的场景里").font(.system(size: 11)).foregroundStyle(.secondary)
                        .fontWeight(.regular)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 360)
    }
}

struct TemplateRow: View {
    @ObservedObject var model: AppModel
    let template: TemplateInfo
    @StateObject private var hover = Flag()

    var body: some View {
        HStack(spacing: 6) {
            Text(template.name)
            if template.modified { Tag(text: "已修改", accent: true) }
            if template.custom { Tag(text: "自定义", accent: false) }
            Button { model.edit(template) } label: {
                Image(systemName: "pencil").font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .opacity(hover.on ? 1 : 0)
            .help("编辑模板")
            .accessibilityLabel("编辑\(template.name)")
            Spacer()
            Toggle("在面板里显示\(template.name)", isOn: Binding(get: { !model.disabledTemplates.contains(template.id) },
                                     set: { model.setTemplate(template.id, enabled: $0) }))
                .toggleStyle(.switch).labelsHidden()
        }
        .contentShape(Rectangle())
        .onHover { hover.on = $0 }
        .onTapGesture(count: 2) { model.edit(template) }
        .contextMenu {
            Button("编辑…") { model.edit(template) }
            Button("复制") { Task { await model.templateAction("duplicate", template.id) } }
            if template.modified {
                Button("恢复默认") { Task { await model.templateAction("reset", template.id) } }
            }
            if template.custom {
                Divider()
                Button("删除", role: .destructive) { Task { await model.templateAction("delete", template.id) } }
            }
        }
    }
}

struct Tag: View {
    let text: String
    let accent: Bool
    var body: some View {
        Text(text).font(.system(size: 11))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(accent ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.quaternary),
                        in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(accent ? Color.accentColor : .secondary)
    }
}

final class TemplateEditorState: ObservableObject {
    @Published var draft: TemplateDraft
    init(_ d: TemplateDraft) { draft = d }
}

struct TemplateEditorView: View {
    @ObservedObject var model: AppModel
    @StateObject var editor: TemplateEditorState

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $editor.draft.name, prompt: Text("比如：周报素材"))
                    TextField("面板里的说明", text: $editor.draft.desc, prompt: Text("一句话说明产出"))
                    TextField("文档标题", text: $editor.draft.docTitle, prompt: Text("{date} {topic}"))
                    let unknown = model.unknownPlaceholders(in: editor.draft.docTitle)
                    if !unknown.isEmpty {
                        Text("只认识 {date}（日期）和 {topic}（AI 起的主题）。"
                             + unknown.map { "{\($0)}" }.joined(separator: "、") + " 会原样出现在标题里。")
                            .font(.system(size: 11)).foregroundStyle(.orange)
                    }
                } header: {
                    Text(editor.draft.isNew ? "新建模板" : "编辑模板：\(editor.draft.name)")
                        .font(.headline).foregroundStyle(.primary)
                }
                Section("提示词") {
                    MarkdownEditor(text: $editor.draft.prompt).frame(height: 320)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                if editor.draft.builtin {
                    Button("恢复默认") {
                        // 只把内置内容填回编辑框，点保存才生效
                        if let d = model.defaultTemplate(for: editor.draft.id) { editor.draft = d }
                    }
                }
                if let err = model.templateError {
                    Text(err).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                Button("取消") { model.editing = nil }.keyboardShortcut(.cancelAction)
                Button("保存") { Task { await model.save(editor.draft) } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(editor.draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 20).padding(.bottom, 18).padding(.top, 4)
        }
        .frame(width: 560, height: 640)
    }
}

// MARK: - 服务

final class LoginItem: ObservableObject {
    @Published var enabled = SMAppService.mainApp.status == .enabled
    /// 没设置成功时告诉用户原因（比如要去系统设置里允许）
    @Published var message: String?

    @MainActor func set(_ on: Bool) {
        message = AppModel.shared.setLaunchAtLogin(on)
        enabled = SMAppService.mainApp.status == .enabled
    }

    func reload() { enabled = SMAppService.mainApp.status == .enabled }
}

struct ServicesView: View {
    @ObservedObject var model: AppModel
    @AppStorage("folderToken") private var folderToken = ""
    @AppStorage("codexModel") private var codexModel = ""
    @AppStorage("codexEffort") private var codexEffort = "medium"
    @AppStorage("cursorModel") private var cursorModel = ""
    @AppStorage("localURL") private var localURL = "http://localhost:11434/v1"
    @AppStorage("localModel") private var localModel = "qwen3:8b"
    @AppStorage("whisperModel") private var whisperModel = ""
    @AppStorage("whisperLang") private var whisperLang = "zh"

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "开发版"
        let b = info?["CFBundleVersion"] as? String
        return b.map { "\(v)（\($0)）" } ?? v
    }
    @AppStorage("cleanupDevice") private var cleanupDevice = false
    @AppStorage("autoProcess") private var autoProcess = false
    @StateObject private var login = LoginItem()
    @AppStorage(UsageService.hiddenKey) private var hiddenUsage = ""

    private func shownInPanel(_ id: String) -> Binding<Bool> {
        Binding(get: { !UsageService.hidden(hiddenUsage).contains(id) }, set: { on in
            var off = UsageService.hidden(hiddenUsage)
            if on { off.remove(id) } else { off.insert(id) }
            hiddenUsage = off.sorted().joined(separator: ",")
        })
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $autoProcess) {
                    Text("插上设备后自动生成")
                    Text("导入完成后，按面板里上次选的场景和方式直接开始，不用再点。")
                }
                Toggle(isOn: Binding(get: { login.enabled }, set: login.set)) {
                    Text("登录时自动启动")
                    Text(login.message ?? "插上设备时 Debrief 得在运行，才能自动导入。")
                        .foregroundStyle(login.message == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                }
                Toggle("导入满 7 天后，清理设备上的录音", isOn: $cleanupDevice)
            } header: { Text("自动") }
            Section {
                ForEach(model.health?.items ?? []) { item in
                    LabeledContent {
                        HStack(spacing: 5) {
                            Circle().fill(item.ok ? Color.green : Color.orange).frame(width: 6, height: 6)
                            Text(item.detail).foregroundStyle(.secondary)
                        }
                    } label: {
                        Text(item.name)
                        if !item.ok { Text(item.fix).textSelection(.enabled) }
                    }
                }
                Button("重新检查") { Task { await model.checkHealth() } }
            } header: { Text("当前方式需要的工具") }
            Section("飞书") {
                LabeledContent("当前账号") { AccountBadge(model: model) }
                TextField("保存到的文件夹", text: $folderToken, prompt: Text("留空则放在云盘根目录"))
            }
            Section {
                ForEach(UsageService.all) { s in
                    UsageSettingsRow(service: s, usage: model.usage[s.id], shown: shownInPanel(s.id))
                }
            } header: {
                Text("用量")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text("打开的会显示在菜单栏面板里。用量向各家账号查询，不消耗额度。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("刷新") { Task { await model.loadUsage(UsageService.all.map(\.id), fresh: true) } }
                        .controlSize(.small)
                }
            }
            Section("Codex") {
                TextField("模型", text: $codexModel, prompt: Text("留空用 Codex 自带的默认模型"))
                Picker("推理强度", selection: $codexEffort) {
                    Text("低").tag("low"); Text("中").tag("medium"); Text("高").tag("high")
                }
            }
            Section("Cursor") {
                TextField("模型", text: $cursorModel, prompt: Text("留空用 Auto（Cursor 自动选模型）"))
            }
            Section("本地") {
                LabeledContent("本地录音库") {
                    Button("在访达中显示") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Debrief"))
                    }
                }
                TextField("模型服务地址", text: $localURL)
                TextField("整理模型", text: $localModel)
                TextField("转写模型文件", text: $whisperModel, prompt: Text("whisper.cpp 的 ggml 模型文件路径"))
                Picker("转写语言", selection: $whisperLang) {
                    Text("中文").tag("zh"); Text("英文").tag("en"); Text("自动识别").tag("auto")
                }
            }
            Section("关于") {
                LabeledContent("版本") { Text(appVersion).textSelection(.enabled) }
                LabeledContent("源码") {
                    Link("github.com/ZhmAAA/debrief", destination: URL(string: "https://github.com/ZhmAAA/debrief")!)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
        .task {
            login.reload()
            await model.loadAccount()
            await model.checkHealth()
            await model.loadUsage(UsageService.all.map(\.id))  // 面板里关掉的订阅，这里也要显示
        }
    }
}

struct AccountBadge: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .trailing, spacing: 1) {
                Text(model.account?.name ?? (model.account == nil ? "读取中…" : "未登录"))
                HStack(spacing: 4) {
                    Circle().fill(ok ? Color.green : Color.orange).frame(width: 6, height: 6)
                    Text(ok ? "来自飞书 CLI · 已登录" : (model.account == nil ? "来自飞书 CLI" : "飞书 CLI 需要重新登录"))
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            avatar
        }
    }

    private var ok: Bool { model.account?.ok == true }

    @ViewBuilder private var avatar: some View {
        if let img = model.avatar {
            Image(nsImage: img).resizable().scaledToFill().frame(width: 28, height: 28).clipShape(Circle())
        } else {
            Circle().fill(.tertiary).frame(width: 28, height: 28)
                .overlay(Text(String(model.account?.name?.prefix(1) ?? "")).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white))
        }
    }
}

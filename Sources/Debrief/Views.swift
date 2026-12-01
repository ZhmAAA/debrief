import ServiceManagement
import SwiftUI

// MARK: - 菜单栏面板

struct PanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(model: model)
            Group {
                switch model.phase {
                case .idle: IdleView(model: model)
                case .running, .failed: ProgressSection(model: model)
                case .finished: ResultSection(model: model)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .frame(width: 360)
        .background(Theme.panel)
    }
}

// ① 识别
struct HeaderView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 11) {
            LogoBadge(size: 34, active: model.device != .disconnected)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mini 2S").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    if model.device == .importing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(connected ? Theme.success : Color.secondary.opacity(0.5))
                            .frame(width: 6, height: 6)
                    }
                    Text(statusText).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            BatteryBadge(showPlaceholder: connected)
            SettingsLink { IconButtonLabel(systemName: "gearshape") }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate(ignoringOtherApps: true) })
                .help("设置")
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var connected: Bool { model.device != .disconnected }

    private var statusText: String {
        switch model.device {
        case .disconnected: return "未连接"
        case .importing: return "正在导入…"
        case let .connected(new, total):
            if new > 0 { return "新导入 \(new) 段 · 可以拔出" }
            return total > 0 ? "已连接 · 录音已同步" : "已连接 · 设备里没有录音"
        }
    }
}

// MARK: - 待处理

struct IdleView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.groups.isEmpty {
            EmptyState()
        } else {
            VStack(alignment: .leading, spacing: 14) {
                // ② 处理片段
                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("录音", trailing: model.groups.count > 1 ? "已选 \(model.selected.count)" : nil)
                    RecordingList(model: model)
                }
                // ③ 选择场景与方式  ④ 模板
                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("场景", trailing: "可多选")
                    HStack(spacing: 8) {
                        ForEach(Scenario.all) { s in ScenarioTile(model: model, scenario: s) }
                    }
                    .opacity(model.engine == "none" ? 0.45 : 1)
                    .disabled(model.engine == "none")
                    MethodCard(model: model)
                    if model.engine != "none" { NoteField(text: $model.note) }
                }
                VStack(spacing: 7) {
                    Button(action: model.startRun) {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles").font(.system(size: 12, weight: .semibold))
                            Text(buttonTitle)
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle(enabled: model.canStart))
                    .disabled(!model.canStart)
                    .keyboardShortcut(.defaultAction)
                    Text(hint).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var buttonTitle: String {
        if model.selected.isEmpty { return "先选一段录音" }
        if model.docsPerRecording == 0 { return "先选一个场景" }
        if model.engine == "none" { return model.docCount > 1 ? "生成 \(model.docCount) 篇逐字稿" : "生成逐字稿文档" }
        return model.docCount > 1 ? "生成 \(model.docCount) 篇飞书文档" : "生成飞书文档"
    }

    private var hint: String {
        var parts = [model.asr == "feishu" ? "音频上传到飞书妙记" : "音频不出本机"]
        if model.engine == "codex" { parts.append("逐字稿交给 Codex 整理") }
        if model.engine == "local" { parts.append("本地模型整理") }
        return parts.joined(separator: " · ")
    }
}

struct SectionLabel: View {
    let text: String
    var trailing: String?
    init(_ text: String, trailing: String? = nil) { self.text = text; self.trailing = trailing }
    var body: some View {
        HStack {
            Text(text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 11)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 4)
    }
}

struct EmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            LogoGlyph().fill(Color.secondary.opacity(0.35)).frame(width: 54, height: 38)
            Text("插上 Mini 2S").font(.system(size: 13, weight: .semibold))
            Text("录音会自动导入到这台 Mac，\n然后在这里一键生成飞书文档。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .card()
    }
}

// MARK: 录音列表

struct RecordingList: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let rows = VStack(spacing: 0) {
            ForEach(Array(model.groups.enumerated()), id: \.element.id) { i, g in
                if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 0.5).padding(.leading, 40) }
                RecordingRow(group: g, isOn: model.selected.contains(g.id),
                             toggle: {
                                 if model.selected.contains(g.id) { model.selected.remove(g.id) }
                                 else { model.selected.insert(g.id) }
                             },
                             open: { model.open($0) })
            }
        }
        Group {
            if model.groups.count > 3 {
                ScrollView { rows }.frame(height: 3.4 * 50)
            } else {
                rows
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .card()
    }
}

struct RecordingRow: View {
    let group: RecordingGroup
    let isOn: Bool
    let toggle: () -> Void
    let open: (String) -> Void
    @StateObject private var hover = Flag()

    var body: some View {
        HStack(spacing: 10) {
            CheckMark(isOn: isOn)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if group.isDone {
                docButton
            } else {
                WaveformView(peaks: group.peaks ?? [], active: isOn).frame(width: 84, height: 22)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(hover.on ? Theme.hover : .clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .onHover { hover.on = $0 }
    }

    private var detail: String {
        if group.job?.status == "failed" { return "\(group.subtitle) · 上次处理失败" }
        if group.isDone { return "\(group.subtitle) · 已生成\(group.docs.map(\.name).joined(separator: "、"))" }
        return group.subtitle
    }

    @ViewBuilder private var docButton: some View {
        if group.docs.count == 1, let d = group.docs.first {
            Button("打开") { open(d.doc_url) }.buttonStyle(PillButtonStyle()).help(d.title)
        } else {
            Menu {
                ForEach(group.docs) { d in Button(d.name) { open(d.doc_url) } }
                if let m = group.job?.minute_url, !m.isEmpty {
                    Divider()
                    Button("妙记原文") { open(m) }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("打开")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 11).padding(.vertical, 4.5)
                .background(Capsule().fill(Theme.accentSoft))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        }
    }
}

struct CheckMark: View {
    let isOn: Bool
    var size: CGFloat = 18
    var body: some View {
        ZStack {
            if isOn {
                Circle().fill(Theme.gradient)
                Image(systemName: "checkmark").font(.system(size: size * 0.5, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
    }
}

struct WaveformView: View {
    let peaks: [Double]
    let active: Bool

    var body: some View {
        GeometryReader { geo in
            let values = peaks.isEmpty ? Array(repeating: 0.12, count: 24) : peaks
            let gap: CGFloat = 1.5
            let w = max(1.5, (geo.size.width - gap * CGFloat(values.count - 1)) / CGFloat(values.count))
            HStack(alignment: .center, spacing: gap) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, v in
                    Capsule().frame(width: w, height: max(2.5, geo.size.height * CGFloat(v)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .foregroundStyle(active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.secondary.opacity(0.3)))
    }
}

// MARK: 场景

struct ScenarioTile: View {
    @ObservedObject var model: AppModel
    let scenario: Scenario

    var body: some View {
        let isOn = model.scenarios.contains(scenario.id)
        let list = model.templates(for: scenario.id)
        let current = model.template(for: scenario.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: scenario.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isOn ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.secondary))
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isOn ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.hover)))
                Spacer()
                CheckMark(isOn: isOn, size: 17)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(scenario.name).font(.system(size: 13, weight: .semibold))
                if list.count > 1 {
                    Menu {
                        ForEach(list) { t in
                            Button { model.chosenTemplate[scenario.id] = t.id } label: {
                                if t.id == current?.id { Label(t.name, systemImage: "checkmark") } else { Text(t.name) }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(current?.name ?? scenario.blurb)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 7.5, weight: .bold))
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.secondary))
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                } else {
                    Text(current?.name ?? scenario.blurb).font(.system(size: 11.5))
                        .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.secondary))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.shadow).offset(y: 1).blur(radius: 2))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(isOn ? Theme.accentSoft : .clear))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(isOn ? Theme.accent.opacity(0.7) : Theme.hairline, lineWidth: isOn ? 1.2 : 0.5))
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(scenario.id) }
    }
}

// MARK: 方式

struct MethodCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            MethodPicker(icon: "waveform", title: "转写", selection: $model.asr,
                         options: [("feishu", "飞书妙记"), ("local", "本地")])
            Rectangle().fill(Theme.hairline).frame(width: 0.5, height: 26)
            MethodPicker(icon: "wand.and.stars", title: "整理", selection: $model.engine,
                         options: [("codex", "Codex"), ("local", "本地模型"), ("none", "不整理")])
        }
        .card(radius: 12)
    }
}

struct MethodPicker: View {
    let icon: String
    let title: String
    @Binding var selection: String
    let options: [(String, String)]

    var body: some View {
        Menu {
            ForEach(options, id: \.0) { id, name in
                Button { selection = id } label: {
                    if id == selection { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.accent).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Text(options.first { $0.0 == selection }?.1 ?? "").font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

struct NoteField: View {
    @Binding var text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.bubble").font(.system(size: 12, weight: .medium))
                .foregroundStyle(.tertiary).frame(width: 18)
            TextField("补充说明（可选），如：重点关注价格", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .card(radius: 12)
    }
}

// MARK: - 进度

struct ProgressSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(model.runningTitle).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(model.queueText).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.bottom, 12)
                ForEach(Array(model.stages.enumerated()), id: \.element.id) { i, s in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 2) {
                            StageIcon(status: s.status).frame(width: 18, height: 18)
                            if i < model.stages.count - 1 {
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(s.status == .done ? Theme.success.opacity(0.5) : Theme.hairline)
                                    .frame(width: 1.5, height: 12)
                            }
                        }
                        HStack {
                            Text(s.name).font(.system(size: 12.5, weight: s.status == .running ? .medium : .regular))
                                .foregroundStyle(s.status == .pending || s.status == .skipped ? .secondary : .primary)
                            Spacer()
                            Text(s.status == .skipped ? "已有，跳过" : (s.status == .running ? s.detail : ""))
                                .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        .frame(height: 18)
                    }
                }
            }
            .padding(14)
            .card()

            if model.phase == .failed {
                Text(model.errorText).font(.system(size: 11.5)).foregroundStyle(Theme.danger)
                    .lineLimit(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.danger.opacity(0.1)))
                HStack(spacing: 8) {
                    Button("返回", action: model.dismissResult).buttonStyle(SecondaryButtonStyle())
                    Button("重试", action: model.retry).buttonStyle(PrimaryButtonStyle(height: 34))
                }
            } else {
                HStack {
                    Text("可以关掉面板，完成后会通知你").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    Spacer()
                    Button("取消", action: model.cancel).buttonStyle(PillButtonStyle())
                }
                .padding(.horizontal, 4)
            }
        }
    }
}

struct StageIcon: View {
    let status: StageStatus
    var body: some View {
        switch status {
        case .pending: Circle().strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1.5).padding(1)
        case .running: ProgressView().controlSize(.small).scaleEffect(0.75)
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Theme.success)
        case .skipped: Image(systemName: "checkmark.circle").font(.system(size: 16)).foregroundStyle(Color.secondary.opacity(0.5))
        case .failed: Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(Theme.danger)
        }
    }
}

// MARK: - 结果

struct ResultSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 8) {
                ZStack {
                    Circle().fill(Theme.gradient).frame(width: 40, height: 40)
                        .shadow(color: Theme.brandBottom.opacity(0.3), radius: 6, y: 3)
                    Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                }
                Text(model.results.count > 1 ? "已生成 \(model.results.count) 篇飞书文档" : "飞书文档已生成")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .padding(.top, 4)

            VStack(spacing: 0) {
                ForEach(Array(model.results.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 0.5).padding(.leading, 44) }
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text.fill").font(.system(size: 13))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 26, height: 26)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.accentSoft))
                        VStack(alignment: .leading, spacing: 2) {
                            // 标题形如「日期 类型｜主题」，日期和类型下一行已有，这里只显示主题
                            Text(r.title.split(separator: "｜").last.map(String.init) ?? r.title)
                                .font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                            Text("\(r.kind) · \(r.groupTitle)").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        Button("打开") { model.open(r.docURL) }.buttonStyle(PillButtonStyle(filled: true))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 52)
                }
            }
            .card()

            HStack(spacing: 8) {
                if !model.minuteURL.isEmpty {
                    Button("妙记原文") { model.open(model.minuteURL) }.buttonStyle(SecondaryButtonStyle())
                }
                Button("完成", action: model.dismissResult).buttonStyle(SecondaryButtonStyle())
            }
            Text("想换个场景再出一篇？点完成后重新选择，不会重复上传。")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
    }
}

// MARK: - 设置

final class LoginItem: ObservableObject {
    @Published var enabled = SMAppService.mainApp.status == .enabled
    func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {}
        enabled = SMAppService.mainApp.status == .enabled
    }
}

struct SettingsView: View {
    @AppStorage("folderToken") private var folderToken = ""
    @AppStorage("codexModel") private var codexModel = "gpt-6.1-sol"
    @AppStorage("codexEffort") private var codexEffort = "medium"
    @AppStorage("localURL") private var localURL = "http://localhost:11434/v1"
    @AppStorage("localModel") private var localModel = "qwen3:8b"
    @AppStorage("whisperModel") private var whisperModel = "~/Downloads/ggml-small-q5_1.bin"
    @AppStorage("cleanupDevice") private var cleanupDevice = false
    @StateObject private var login = LoginItem()

    var body: some View {
        Form {
            Section("通用") {
                Toggle("登录时自动启动", isOn: Binding(get: { login.enabled }, set: login.set))
                Toggle("导入满 7 天后，清理设备上的录音", isOn: $cleanupDevice)
                LabeledContent("本地录音库") {
                    Button("在访达中显示") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Debrief"))
                    }
                }
            }
            Section("飞书") {
                TextField("文件夹 token", text: $folderToken, prompt: Text("留空则放在云盘根目录"))
            }
            Section("Codex") {
                TextField("模型", text: $codexModel)
                Picker("推理强度", selection: $codexEffort) {
                    Text("低").tag("low"); Text("中").tag("medium"); Text("高").tag("high")
                }
            }
            Section("本地") {
                TextField("模型服务地址", text: $localURL)
                TextField("整理模型", text: $localModel)
                TextField("whisper 模型文件", text: $whisperModel)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

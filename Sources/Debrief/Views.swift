import SwiftUI

// 菜单栏面板：照 macOS 自带的 Wi‑Fi / 蓝牙菜单的样式——系统字体、圆形图标表示选中、细分隔线。

struct PanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HeaderView(model: model)
            MenuDivider()
            if model.showLoginPrompt && model.phase == .idle { LoginPromptBanner(model: model) }
            switch model.phase {
            case .running, .failed:
                ProgressSection(model: model)
            case .idle:
                // 录音已经在本机了：拔掉设备后照样能看列表、打开文档、接着处理
                if model.groups.isEmpty && model.lastHidden == nil {
                    EmptyState()
                } else {
                    IdleSection(model: model)
                }
            }
            MenuDivider()
            FooterRows()
        }
        .padding(6)
        .frame(width: 320)
        .background(PanelGlassBackground().ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshUsageIfStale()
        }
    }
}

// MARK: - 通用小部件

struct MenuDivider: View {
    var body: some View {
        Divider().padding(.horizontal, 8).padding(.vertical, 5)
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String?
    var body: some View {
        HStack {
            Text(title).fontWeight(.semibold)
            Spacer()
            if let trailing { Text(trailing) }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 3)
    }
}

/// 一行可点的菜单项，悬停时有浅色底
struct MenuRow<Content: View>: View {
    var action: () -> Void
    @ViewBuilder var content: Content
    @StateObject private var hover = Flag()

    var body: some View {
        Button(action: action) {
            content
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(hover.on ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
        .onHover { hover.on = $0 }
    }
}

/// macOS 26 起用系统的 Liquid Glass 按钮，老系统退回到标准样式
struct NativeButton: ViewModifier {
    var prominent = false
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

extension View {
    func nativeButton(prominent: Bool = false) -> some View { modifier(NativeButton(prominent: prominent)) }
}

enum CircleStyle { case selected, normal, done, failed }

/// 左侧圆形图标：选中是系统蓝，已生成是灰色对勾，失败是橙色感叹号；dot 为新生成未打开的蓝点
struct CircleIcon: View {
    let symbol: String
    var style: CircleStyle = .normal
    var dot = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                Circle().fill(background)
                Image(systemName: style == .done ? "checkmark" : (style == .failed ? "exclamationmark" : symbol))
                    .font(.system(size: style == .done || style == .failed ? 12 : 12.5,
                                  weight: style == .done || style == .failed ? .bold : .medium))
                    .foregroundStyle(foreground)
            }
            .frame(width: 26, height: 26)
            if dot {
                Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                    .offset(x: 3, y: -2)
            }
        }
    }

    private var background: AnyShapeStyle {
        switch style {
        case .selected: return AnyShapeStyle(Color.accentColor)
        case .normal: return AnyShapeStyle(.quaternary)
        case .done: return dot ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quinary)
        case .failed: return AnyShapeStyle(Color.orange.opacity(0.2))
        }
    }

    private var foreground: AnyShapeStyle {
        switch style {
        case .selected: return AnyShapeStyle(Color.white)
        case .normal: return AnyShapeStyle(.primary)
        case .done: return dot ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
        case .failed: return AnyShapeStyle(Color.orange)
        }
    }
}

// MARK: - 顶部：设备

struct HeaderView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var battery = BatteryMonitor.shared

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .bold))
                HStack(spacing: 4) {
                    if model.device == .importing { ProgressView().controlSize(.mini) }
                    Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if model.device != .disconnected { BatteryBadge() }
        }
        .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 1)
    }

    private var title: String {
        guard model.device != .disconnected else { return "Debrief" }
        if let bt = battery.deviceName, !bt.isEmpty {
            return bt.replacingOccurrences(of: #"\s+(TX|RX)?-?\d{4,}$"#, with: "", options: .regularExpression)
        }
        return model.deviceName.isEmpty ? "录音设备" : model.deviceName
    }

    private var status: String {
        switch model.device {
        case .disconnected: return model.groups.isEmpty ? "未连接录音设备" : "未连接 · 录音都在这台 Mac 上"
        case .importing: return "正在导入录音…"
        case let .connected(new, total):
            if new > 0 { return "已连接 · 新导入 \(new) 段录音，可以拔出" }
            return total > 0 ? "已连接 · 录音已同步，可以拔出" : "已连接 · 设备里没有录音"
        case let .attention(message): return "已连接 · \(message)"
        }
    }
}

// MARK: - 待处理

struct IdleSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let g = model.lastHidden { HiddenBanner(model: model, group: g) }
            else if model.newDocCount > 0 { NewDocsBanner(model: model) }
            if !model.healthProblems.isEmpty { HealthBanner(model: model) }
            UsageStrip(model: model)
            RecordingsList(model: model)
            MenuDivider()
            SectionHeader(title: "场景", trailing: "可多选")
            ForEach(model.enabledTemplates) { t in
                MenuRow(action: { model.toggleScene(t.id) }) {
                    HStack(spacing: 9) {
                        CircleIcon(symbol: t.icon, style: model.scenes.contains(t.id) ? .selected : .normal)
                        Text(t.name).font(.system(size: 13))
                        Spacer(minLength: 6)
                        Text(t.desc).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                // 读屏时念出场景名和说明，并告诉用户选没选中（之前只能靠圆圈颜色分辨）
                .accessibilityLabel("\(t.name)，\(t.desc)")
                .accessibilityAddTraits(model.scenes.contains(t.id) ? .isSelected : [])
                .padding(.vertical, -1)
                .opacity(model.engine == "none" ? 0.4 : 1)
                .disabled(model.engine == "none")
            }
            MenuDivider()
            OptionMenuRow(title: "转写", value: $model.asr,
                          options: [("feishu", "飞书妙记"), ("local", "本地")])
            OptionMenuRow(title: "整理", value: $model.engine,
                          options: [("codex", "Codex"), ("cursor", "Cursor"), ("local", "本地模型"), ("none", "不整理")])
            if model.engine != "none" {
                TextField("补充说明（可选），如：重点关注价格", text: $model.note)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.horizontal, 8).padding(.top, 4)
            }
            GenerateRow(model: model)
                .padding(.bottom, 4)
        }
    }
}

/// 主操作“生成飞书文档”：浅蓝底 + 蓝色字，整行、没有图标。
/// 和顶部“刚生成 N 篇飞书文档”提示是同一种样式；悬停时底色稍深，不可用时变成灰底灰字。
struct GenerateRow: View {
    @ObservedObject var model: AppModel
    @StateObject private var hover = Flag()

    var body: some View {
        let enabled = model.canStart
        Button(action: model.requestRun) {
            Text(model.buttonTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity, minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(enabled ? AnyShapeStyle(Color.accentColor.opacity(hover.on ? 0.22 : 0.14))
                          : AnyShapeStyle(.quaternary)))
        .onHover { hover.on = $0 }
        .disabled(!enabled)
        .keyboardShortcut(.defaultAction)
        .accessibilityLabel(model.buttonTitle)
        // 和上面的补充说明输入框、分隔线左右对齐
        .padding(.horizontal, 8).padding(.top, 8)
    }
}

struct NewDocsBanner: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.accentColor)
            Text("刚生成 \(model.newDocCount) 篇飞书文档").font(.system(size: 12))
            Spacer()
            Button("全部打开", action: model.openAllNew)
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
    }
}

/// 处理要用到的工具没装、没登录：说清楚缺什么、怎么解决
struct HealthBanner: View {
    @ObservedObject var model: AppModel
    @StateObject private var checking = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
                    .foregroundStyle(.orange)
                Text("开始之前还差一步").font(.system(size: 12, weight: .semibold))
                Spacer()
                if checking.on {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("重新检查") {
                        checking.on = true
                        Task { await model.checkHealth(); checking.on = false }
                    }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.accentColor)
                }
            }
            ForEach(model.healthProblems) { p in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(p.name)：\(p.detail)").font(.system(size: 11, weight: .medium))
                    Text(p.fix).font(.system(size: 11)).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
    }
}

/// 第一次打开时问一次：开机自动启动（插上设备时 Debrief 得在运行，才能自动导入）
struct LoginPromptBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("让 Debrief 开机自动启动？").font(.system(size: 12, weight: .semibold))
            Text("插上录音设备时它得在运行，才能自动导入。").font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer()
                Button("不用了") { model.answerLoginPrompt(enable: false) }.nativeButton().controlSize(.small)
                Button("开机启动") { model.answerLoginPrompt(enable: true) }
                    .nativeButton(prominent: true).tint(.accentColor).controlSize(.small)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
    }
}

struct HiddenBanner: View {
    @ObservedObject var model: AppModel
    let group: RecordingGroup
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "eye.slash").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            Text("已从列表移除 \(group.title)").font(.system(size: 12)).lineLimit(1)
            Spacer()
            Button("撤销", action: model.undoHide)
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
    }
}

struct RecordingsList: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let list = model.visibleGroups
        SectionHeader(title: "录音", trailing: list.isEmpty ? nil : "已选 \(model.selected.count)")
        if list.isEmpty {
            Text(model.olderCount > 0 ? "没有待处理的录音" : "还没有录音").font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 6)
        } else {
            let rows = VStack(spacing: 0) {
                ForEach(list) { g in RecordingRow(model: model, group: g) }
            }
            if list.count > 5 {
                ScrollView { rows }.frame(height: 5 * 38)
            } else {
                rows
            }
        }
        if model.olderCount > 0 {
            MenuRow(action: { model.showOlder.toggle() }) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(model.showOlder ? 90 : 0))
                    Text(model.showOlder ? "收起更早的录音" : "更早的录音")
                    Spacer()
                    Text("\(model.olderCount) 场")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.leading, 6)
            }
        }
    }
}

struct RecordingRow: View {
    @ObservedObject var model: AppModel
    let group: RecordingGroup

    var body: some View {
        let isOn = model.selected.contains(group.id)
        let seen = (group.isDone || group.isSilent) && !group.isNew && !isOn
        let attention = group.isFailed || group.isChanged
        HStack(spacing: 2) {
            MenuRow(action: { model.toggle(group) }) {
                HStack(spacing: 9) {
                    CircleIcon(symbol: "waveform", style: style(isOn), dot: group.isNew && !isOn)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.title).font(.system(size: 13))
                        Text(group.subtitle).font(.system(size: 11)).lineLimit(1)
                            .foregroundStyle(attention ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    }
                    .foregroundStyle(seen ? .secondary : .primary)
                }
            }
            .accessibilityLabel("\(group.title)，\(group.subtitle)")
            .accessibilityAddTraits(isOn ? .isSelected : [])
            if !group.docs.isEmpty { openButton }
        }
        .contextMenu {
            if !group.docs.isEmpty {
                ForEach(group.docs) { d in Button("打开\(d.name)") { model.open(d, of: group) } }
                Divider()
            }
            Button("在访达中显示本机文件") { model.revealLocal(group) }
            if !model.recorderVolumes.isEmpty {
                Button("在访达中显示设备上的文件") { model.revealOnDevice(group) }
            }
            Divider()
            Button("从列表移除") { model.hide(group) }
                .disabled(model.phase == .running)
        }
    }

    private func style(_ isOn: Bool) -> CircleStyle {
        if isOn { return .selected }
        if group.isFailed || group.isChanged { return .failed }
        if group.isDone || group.isSilent { return .done }
        return .normal
    }

    @ViewBuilder private var openButton: some View {
        let docs = group.docs
        if docs.count == 1, let d = docs.first {
            Button { model.open(d, of: group) } label: { arrow }
                .buttonStyle(.plain).help("在飞书中打开：\(d.title)")
                .accessibilityLabel("在飞书中打开\(d.name)")
        } else {
            Menu {
                ForEach(docs) { d in Button(d.name) { model.open(d, of: group) } }
                if let m = group.job?.minute_url, !m.isEmpty {
                    Divider()
                    Button("妙记原文") { model.open(m) }
                }
            } label: { arrow }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("在飞书中打开")
            .accessibilityLabel("在飞书中打开文档")
        }
    }

    private var arrow: some View {
        Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24).contentShape(Rectangle())
            .padding(.trailing, 6)
    }
}

/// 「转写　飞书妙记 ⌃⌄」这种一行：左边名称，右边当前值，点开是菜单
struct OptionMenuRow: View {
    let title: String
    @Binding var value: String
    let options: [(String, String)]

    var body: some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Menu {
                ForEach(options, id: \.0) { id, name in
                    Button { value = id } label: {
                        if id == value { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(options.first { $0.0 == value }?.1 ?? "")
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
    }
}

// MARK: - 未连接

struct EmptyState: View {
    var body: some View {
        VStack(spacing: 6) {
            LogoGlyph().fill(.tertiary).frame(width: 46, height: 32)
            Text("插上录音设备").font(.system(size: 13, weight: .semibold)).padding(.top, 6)
            Text("录音会自动导入到这台 Mac，\n然后在这里选场景、生成飞书文档。")
                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 24)
    }
}

// MARK: - 处理中 / 失败

struct ProgressSection: View {
    @ObservedObject var model: AppModel

    /// 没处理完的全是“没有说话内容”：不是出错，重试也没用
    private var allSilent: Bool {
        !model.batchFailures.isEmpty && model.batchFailures.allSatisfy(\.silent)
    }

    private var failureTitle: String {
        if allSilent { return "没有说话内容" }
        let n = model.batchFailures.filter { !$0.silent }.count
        return n > 1 ? "\(n) 场没处理完" : "没处理完"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: model.phase == .failed ? failureTitle : "正在处理",
                          trailing: model.phase == .failed ? nil
                              : (model.queueTotal > 1 ? "第 \(model.queueIndex) 场，共 \(model.queueTotal) 场" : nil))
            if let g = model.runningGroup {
                HStack(spacing: 9) {
                    CircleIcon(symbol: "waveform", style: model.phase == .failed ? .failed : .selected)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(g.title).font(.system(size: 13))
                        Text(g.lengthText).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
            }
            ProgressView(value: model.progress)
                .progressViewStyle(.linear)
                .tint(model.phase == .failed ? Color.orange : .accentColor)
                .padding(.horizontal, 8).padding(.top, 3).padding(.bottom, 6)
            ForEach(model.stages) { s in
                HStack(spacing: 9) {
                    StageIcon(status: s.status).frame(width: 16, height: 16)
                    Text(s.name).font(.system(size: 13, weight: s.status == .running ? .semibold : .regular))
                        .foregroundStyle(s.status == .pending || s.status == .skipped ? .secondary : .primary)
                    Spacer(minLength: 6)
                    Text(s.status == .skipped ? "已有，跳过" : s.detail)
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.leading, 13).padding(.trailing, 8).padding(.vertical, 4)
            }
            if model.phase == .failed {
                Text(model.errorText).font(.system(size: 11))
                    .foregroundStyle(allSilent ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                    .lineLimit(6).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8).padding(.top, 6)
                HStack(spacing: 8) {
                    Spacer()
                    if model.batchFailures.contains(where: \.silent) {
                        Button("从列表移除", action: model.hideSilentFailures).nativeButton()
                    }
                    Button("返回", action: model.dismissFailure).nativeButton()
                    if !allSilent {
                        Button("重试", action: model.retry).nativeButton(prominent: true).tint(.accentColor)
                    }
                }
                .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
            } else {
                if let n = model.nextGroup {
                    Text("接下来：\(n.title) · \(n.duration_text)").font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 4)
                }
                MenuDivider()
                HStack {
                    Spacer()
                    Button("取消", action: model.cancel).nativeButton().controlSize(.small)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
            }
        }
    }
}

struct StageIcon: View {
    let status: StageStatus
    var body: some View {
        switch status {
        case .pending: Circle().strokeBorder(.tertiary, lineWidth: 1.5).padding(3.5)
        case .running: ProgressView().controlSize(.small).scaleEffect(0.7)
        case .done: Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.accentColor)
        case .skipped: Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.accentColor.opacity(0.5))
        case .failed: Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.red)
        }
    }
}

// MARK: - 底部

struct FooterRows: View {
    @StateObject private var hoverSettings = Flag()
    @StateObject private var hoverQuit = Flag()

    var body: some View {
        VStack(spacing: 0) {
            SettingsLink {
                Text("设置").font(.system(size: 13))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hoverSettings.on ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
            .onHover { hoverSettings.on = $0 }
            .simultaneousGesture(TapGesture().onEnded { NSApp.activate(ignoringOtherApps: true) })
            .keyboardShortcut(",", modifiers: .command)

            Button { NSApp.terminate(nil) } label: {
                Text("退出 Debrief").font(.system(size: 13))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hoverQuit.on ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
            .onHover { hoverQuit.on = $0 }
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}

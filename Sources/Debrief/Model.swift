import AppKit
import DiskArbitration
import SwiftUI
import UserNotifications

enum DeviceState: Equatable {
    case disconnected
    case importing
    case connected(newCount: Int, total: Int)
}

enum StageStatus { case pending, running, done, skipped, failed }

struct StageRow: Identifiable {
    let id: String
    let name: String
    var status: StageStatus = .pending
    var detail: String = ""
}

enum Phase: Equatable { case idle, running, failed }

/// 设置里编辑中的模板（新建时 id 为空）
struct TemplateDraft: Identifiable {
    var id: String
    var name: String
    var desc: String
    var docTitle: String
    var prompt: String
    var icon: String
    var builtin: Bool
    var isNew: Bool
}

@MainActor
final class AppModel: NSObject, ObservableObject {
    static let shared = AppModel()
    private let defaults = UserDefaults.standard

    // 设备与录音
    @Published var device: DeviceState = .disconnected
    @Published var deviceName = ""
    @Published var groups: [RecordingGroup] = []
    @Published var templates: [TemplateInfo] = []
    @Published var selected: Set<String> = []
    @Published var showOlder = false
    /// 刚从列表移除的录音，用于面板里的“撤销”
    @Published var lastHidden: RecordingGroup?
    private var hideToken = 0

    // 场景（模板）、方式（记住上次选择）
    @Published var scenes: Set<String> { didSet { defaults.set(Array(scenes), forKey: "selectedScenes") } }
    @Published var disabledTemplates: Set<String> { didSet { defaults.set(Array(disabledTemplates), forKey: "disabledTemplates") } }
    @Published var asr: String { didSet { defaults.set(asr, forKey: "asr") } }
    @Published var engine: String { didSet { defaults.set(engine, forKey: "engine") } }
    @Published var note = ""

    // 运行状态
    @Published var phase: Phase = .idle
    @Published var stages: [StageRow] = []
    @Published var runningGroup: RecordingGroup?
    @Published var queueIndex = 0
    @Published var queueTotal = 0
    @Published var nextGroup: RecordingGroup?
    @Published var errorText = ""
    @Published var iconFrame = 0

    // 设置窗口
    @Published var stats: Stats?
    @Published var account: AccountInfo?
    @Published var avatar: NSImage?
    @Published var editing: TemplateDraft?

    private var queue: [RecordingGroup] = []
    private var process: Process?
    private var volumeURL: URL?
    private var mediaName = ""
    private var iconTimer: Timer?
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    override init() {
        Self.migrateLegacySettings()
        let d = UserDefaults.standard
        scenes = Set((d.array(forKey: "selectedScenes") as? [String]) ?? ["meeting"])
        disabledTemplates = Set((d.array(forKey: "disabledTemplates") as? [String]) ?? [])
        asr = d.string(forKey: "asr") ?? "feishu"
        engine = d.string(forKey: "engine") ?? "codex"
        super.init()
    }

    /// 改名前的 App 标识是 local.mini2s.menubar。首次以 Debrief 启动时把旧设置拷过来，只做一次。
    private static func migrateLegacySettings() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromMini2S"),
              let old = UserDefaults(suiteName: "local.mini2s.menubar") else { return }
        let keys = ["asr", "engine", "folderToken", "codexModel", "codexEffort", "localURL", "localModel",
                    "whisperModel", "cleanupDevice", "batteryDeviceName"]
        for key in keys where d.object(forKey: key) == nil {
            if let value = old.object(forKey: key) { d.set(value, forKey: key) }
        }
        d.set(true, forKey: "migratedFromMini2S")
    }

    func setting(_ key: String, _ fallback: String) -> String {
        let v = defaults.string(forKey: key) ?? ""
        return v.isEmpty ? fallback : v
    }

    // MARK: 启动

    /// 调试运行（截图 / 自动跑流程），不显示菜单栏图标、不弹通知
    static var isHeadless: Bool {
        CommandLine.arguments.contains("--snapshot") || CommandLine.arguments.contains("--autorun")
    }

    func start() {
        // 只保留一份：已经有一个在跑时，新开的这个直接退出（调试运行除外）
        if !Self.isHeadless, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(volumeChanged), name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumeChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        if canNotify, !Self.isHeadless {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            let process = UNNotificationAction(identifier: "PROCESS", title: "开始处理", options: [])
            center.setNotificationCategories([
                UNNotificationCategory(identifier: "NEW_RECORDINGS", actions: [process], intentIdentifiers: [])
            ])
        }
        BatteryMonitor.shared.start()
        Task {
            await refresh()
            await checkVolumes(notify: false)
            if let dir = Snapshot.directory { await Snapshot.run(model: self, dir: dir) }
            if CommandLine.arguments.contains("--autorun") { await autorun() }
        }
    }

    @objc private nonisolated func volumeChanged(_ n: Notification) {
        Task { @MainActor in await self.checkVolumes(notify: true) }
    }

    // MARK: 识别设备

    /// 卷名是 "NO NAME"，不可靠；按设备介质名或录音文件夹命名识别。返回介质名（识别不到为 nil）。
    private func recorderMediaName(_ url: URL) -> String? {
        var media: String?
        if let session = DASessionCreate(kCFAllocatorDefault),
           let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
           let desc = DADiskCopyDescription(disk) as? [String: Any] {
            media = desc[kDADiskDescriptionMediaNameKey as String] as? String
            if let m = media, m.localizedCaseInsensitiveContains("Mic Tx") { return m }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let hasRecordings = names.contains { $0.range(of: #"^TX_MIC\d+_\d{8}_\d{6}$"#, options: .regularExpression) != nil }
        return hasRecordings ? (media ?? url.lastPathComponent) : nil
    }

    /// 面板标题：识别到什么设备就显示什么名字。蓝牙连着时用蓝牙名（去掉序列号），否则用 U 盘的介质名。
    func updateDeviceName() {
        if let bt = BatteryMonitor.shared.deviceName, !bt.isEmpty {
            deviceName = bt.replacingOccurrences(of: #"\s+(TX|RX)?-?\d{4,}$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        } else {
            deviceName = mediaName
        }
    }

    func checkVolumes(notify: Bool) async {
        let vols = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        var found: (URL, String)?
        for v in vols where v.path.hasPrefix("/Volumes/") {
            if let name = recorderMediaName(v) { found = (v, name); break }
        }
        // DiskArbitration 报的介质名形如 "Wireless Mic Tx Media"，去掉末尾的 Media
        let cleanedMedia = found.map {
            $0.1.replacingOccurrences(of: #"\s+Media$"#, with: "", options: .regularExpression)
        }
        guard let (vol, _) = found, let media = cleanedMedia else {
            volumeURL = nil
            device = .disconnected
            return
        }
        mediaName = media
        updateDeviceName()
        if volumeURL == vol, device != .disconnected { return }
        volumeURL = vol
        device = .importing
        var args = ["import", "--volume", vol.path]
        if defaults.bool(forKey: "cleanupDevice") { args += ["--cleanup-days", "7"] }
        let res = try? await Core.decode(ImportOutput.self, args)
        await refresh()
        device = .connected(newCount: res?.imported ?? 0, total: res?.total ?? 0)
        if let res, res.imported > 0 {
            let fresh = groups.filter { !$0.isDone }.map(\.id)
            selected = Set(fresh)
            if notify { notifyNewRecordings(count: fresh.count) }
        }
    }

    func refresh() async {
        guard let out = try? await Core.decode(ListOutput.self, ["list"]) else { return }
        groups = out.groups
        templates = out.templates
        scenes = scenes.intersection(Set(enabledTemplates.map(\.id)))
        selected = selected.intersection(Set(groups.map(\.id)))
        if selected.isEmpty, phase == .idle {
            selected = Set(groups.filter { !$0.isDone }.map(\.id))
        }
    }

    // MARK: 录音列表（未处理的全显示；最近 7 天已生成的置灰；更早的收起）

    private var cutoff: Date { Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast }

    var visibleGroups: [RecordingGroup] {
        groups.filter { !$0.isDone || $0.isNew || $0.startDate >= cutoff || showOlder }
    }

    var olderCount: Int { groups.filter { $0.isDone && !$0.isNew && $0.startDate < cutoff }.count }

    var newDocCount: Int { groups.filter(\.isNew).reduce(0) { $0 + $1.docs.count } }

    /// 从列表移除：整场录音隐藏，以后插上设备也不再导入；本地和设备上的文件都不删
    func hide(_ g: RecordingGroup) {
        selected.remove(g.id)
        groups.removeAll { $0.id == g.id }
        lastHidden = g
        hideToken += 1
        let token = hideToken
        Task {
            _ = try? await Core.run(["hide", "--group", g.id])
            await refresh()
            try? await Task.sleep(for: .seconds(8))
            if hideToken == token { lastHidden = nil }
        }
    }

    func undoHide() {
        guard let g = lastHidden else { return }
        lastHidden = nil
        Task {
            _ = try? await Core.run(["unhide", "--group", g.id])
            await refresh()
        }
    }

    func toggle(_ g: RecordingGroup) {
        if selected.contains(g.id) { selected.remove(g.id) } else { selected.insert(g.id) }
    }

    // MARK: 场景（启用的模板）

    var enabledTemplates: [TemplateInfo] { templates.filter { !disabledTemplates.contains($0.id) } }

    func toggleScene(_ id: String) {
        if scenes.contains(id) { scenes.remove(id) } else { scenes.insert(id) }
    }

    var activeTemplates: [TemplateInfo] { enabledTemplates.filter { scenes.contains($0.id) } }
    var docsPerRecording: Int { engine == "none" ? 1 : activeTemplates.count }
    var docCount: Int { selected.count * docsPerRecording }
    var canStart: Bool { !selected.isEmpty && docsPerRecording > 0 && phase != .running }

    var buttonTitle: String {
        if selected.isEmpty { return "先选一段录音" }
        if docsPerRecording == 0 { return "先选一个场景" }
        if engine == "none" { return docCount > 1 ? "生成 \(docCount) 篇逐字稿" : "生成逐字稿文档" }
        return docCount > 1 ? "生成 \(docCount) 篇飞书文档" : "生成飞书文档"
    }

    var hint: String {
        var parts = [asr == "feishu" ? "音频上传到飞书妙记" : "音频不出本机"]
        if engine == "codex" { parts.append("逐字稿交给 Codex 整理") }
        if engine == "local" { parts.append("本地模型整理") }
        return parts.joined(separator: " · ")
    }

    // MARK: 运行流水线

    var progress: Double {
        guard !stages.isEmpty else { return 0 }
        let done = stages.filter { $0.status == .done || $0.status == .skipped }.count
        let running = stages.contains { $0.status == .running } ? 0.5 : 0
        return (Double(done) + running) / Double(stages.count)
    }

    func startRun() {
        guard canStart else { return }
        queue = groups.filter { selected.contains($0.id) }.sorted { $0.start < $1.start }
        queueTotal = queue.count
        queueIndex = 0
        errorText = ""
        phase = .running
        startIconAnimation()
        runNext()
    }

    private func runNext() {
        guard !queue.isEmpty else {
            phase = .idle
            note = ""
            stopIconAnimation()
            selected = []
            Task { await refresh(); notifyDone() }
            return
        }
        let g = queue.removeFirst()
        let tpls = activeTemplates
        runningGroup = g
        nextGroup = queue.first
        queueIndex += 1
        var rows = [StageRow(id: "merge", name: "合并片段")]
        if asr == "feishu" { rows.append(StageRow(id: "upload", name: "上传到飞书")) }
        rows.append(StageRow(id: "transcribe", name: asr == "feishu" ? "妙记转写" : "本地转写"))
        if engine == "none" {
            rows.append(StageRow(id: "doc:transcript", name: "写入逐字稿"))
        } else {
            // 「生成会议纪要」「生成需求清单」：说明是个简短名词时用说明，否则用模板名
            rows += tpls.map { t in
                let kind = (t.desc.isEmpty || t.desc.contains("、") || t.desc.count > 6) ? t.name : t.desc
                return StageRow(id: "doc:\(t.id)", name: "生成\(kind)", detail: kind == t.name ? "" : t.name)
            }
        }
        stages = rows

        var args = ["run", "--group", g.id, "--asr", asr, "--engine", engine,
                    "--template", tpls.map(\.id).joined(separator: ","),
                    "--codex-model", setting("codexModel", "gpt-6.1-sol"),
                    "--codex-effort", setting("codexEffort", "medium"),
                    "--local-url", setting("localURL", "http://localhost:11434/v1"),
                    "--local-model", setting("localModel", "qwen3:8b"),
                    "--whisper-model", setting("whisperModel", "~/Downloads/ggml-small-q5_1.bin")]
        if !note.isEmpty { args += ["--note", note] }
        let folder = setting("folderToken", "")
        if !folder.isEmpty { args += ["--folder-token", folder] }
        if CommandLine.arguments.contains("--no-publish") { args.append("--no-publish") }

        var finished = false
        process = Core.stream(args, onEvent: { [weak self] ev in
            guard let self else { return }
            if let stage = ev.stage, let state = ev.state,
               let i = self.stages.firstIndex(where: { $0.id == stage }) {
                switch state {
                case "start", "progress": self.stages[i].status = .running
                case "done": self.stages[i].status = .done
                case "skip": self.stages[i].status = .skipped
                default: break
                }
                if let msg = ev.msg { self.stages[i].detail = msg }
            }
            if ev.done == true { finished = true }
            if let err = ev.error {
                finished = true
                self.fail(err, stage: ev.stage)
            }
        }, onExit: { [weak self] code in
            guard let self, self.phase == .running else { return }
            if !finished { self.fail(code == 15 ? "已取消" : "流程意外退出（\(code)）", stage: nil) }
            else { self.runNext() }
        })
        if process == nil { fail("无法启动处理流程（找不到 python3）", stage: nil) }
    }

    private func fail(_ message: String, stage: String?) {
        if let i = stages.firstIndex(where: { $0.id == stage ?? "" || $0.status == .running }) {
            stages[i].status = .failed
        }
        errorText = message
        queue = []
        phase = .failed
        stopIconAnimation()
        Task { await refresh() }
    }

    func cancel() {
        process?.terminate()
        process = nil
        queue = []
        phase = .idle
        stopIconAnimation()
        Task { await refresh() }
    }

    func dismissFailure() {
        phase = .idle
        errorText = ""
        Task { await refresh() }
    }

    func retry() {
        phase = .idle
        startRun()
    }

    // MARK: 菜单栏图标动画（处理中三根竖条跳动）

    private func startIconAnimation() {
        iconTimer?.invalidate()
        iconTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.iconFrame += 1 }
        }
    }

    private func stopIconAnimation() {
        iconTimer?.invalidate()
        iconTimer = nil
    }

    // MARK: 打开文档

    func open(_ urlString: String?) {
        guard let s = urlString, let url = URL(string: s) else { return }
        NSWorkspace.shared.open(url)
    }

    func open(_ doc: DocInfo, of group: RecordingGroup) {
        open(doc.doc_url)
        markOpened(group)
    }

    func openAllNew() {
        for g in groups where g.isNew {
            for d in g.docs { open(d.doc_url) }
            markOpened(g)
        }
    }

    private func markOpened(_ g: RecordingGroup) {
        guard g.isNew else { return }
        Task {
            _ = try? await Core.run(["mark-opened", "--group", g.id])
            await refresh()
        }
    }

    // MARK: 设置

    func loadStats() async {
        if Snapshot.directory != nil, stats != nil { return }
        stats = try? await Core.decode(Stats.self, ["stats"])
    }

    func loadAccount() async {
        if Snapshot.directory != nil, account != nil { return }
        let info = try? await Core.decode(AccountInfo.self, ["account"])
        account = info ?? AccountInfo(ok: false, name: nil, avatar: nil, error: "读取失败")
        guard let s = info?.avatar, let url = URL(string: s) else { avatar = nil; return }
        let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Debrief/cache/avatar.img")
        if let (data, _) = try? await URLSession.shared.data(from: url), let img = NSImage(data: data) {
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache)
            avatar = img
        } else {
            avatar = NSImage(contentsOf: cache)
        }
    }

    func setTemplate(_ id: String, enabled: Bool) {
        if enabled { disabledTemplates.remove(id) } else { disabledTemplates.insert(id); scenes.remove(id) }
    }

    func edit(_ t: TemplateInfo) {
        editing = TemplateDraft(id: t.id, name: t.name, desc: t.desc, docTitle: t.doc_title,
                                prompt: t.prompt, icon: t.icon, builtin: t.builtin, isNew: false)
    }

    func newTemplate() {
        editing = TemplateDraft(id: "", name: "", desc: "", docTitle: "{date} {topic}",
                                prompt: "## 要点\n\n## 待办\n", icon: "doc.text", builtin: false, isNew: true)
    }

    func save(_ d: TemplateDraft) async {
        let payload: [String: String] = ["id": d.id, "name": d.name, "desc": d.desc,
                                         "doc_title": d.docTitle, "prompt": d.prompt, "icon": d.icon]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await Core.run(["template", "save"], input: data)
        editing = nil
        await refresh()
    }

    func templateAction(_ action: String, _ id: String) async {
        _ = try? await Core.run(["template", action, "--id", id])
        if action == "delete" { disabledTemplates.remove(id); scenes.remove(id) }
        await refresh()
    }

    /// 内置模板的原始内容（用于「恢复默认」）
    func defaultTemplate(for id: String) -> TemplateDraft? {
        let url = Core.scriptURL.deletingLastPathComponent().appendingPathComponent("templates/\(id).md")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parts = text.components(separatedBy: "---")
        guard parts.count >= 3 else { return nil }
        var meta: [String: String] = [:]
        for line in parts[1].split(separator: "\n") {
            guard let i = line.firstIndex(of: ":") else { continue }
            meta[String(line[..<i]).trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: i)...].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
        let prompt = parts[2...].joined(separator: "---").trimmingCharacters(in: .whitespacesAndNewlines)
        return TemplateDraft(id: id, name: meta["name"] ?? id, desc: meta["desc"] ?? "",
                             docTitle: meta["doc_title"] ?? "{date} {topic}", prompt: prompt,
                             icon: meta["icon"] ?? "doc.text", builtin: true, isNew: false)
    }

    /// 调试用：`Debrief --autorun [--all] [--no-publish]` 按当前设置处理录音，把进度打印到终端后退出。
    private func autorun() async {
        if CommandLine.arguments.contains("--all") { selected = Set(groups.map(\.id)) }
        else { selected = Set(groups.filter { !$0.isDone }.map(\.id)) }
        print("autorun groups:", selected.sorted(), "templates:", activeTemplates.map(\.id))
        startRun()
        var last = ""
        while phase == .running {
            let line = stages.map { "\($0.name)=\($0.status)" }.joined(separator: " ")
            if line != last { print(line); last = line }
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .milliseconds(800))
        print("phase:", phase, "error:", errorText)
        for g in groups where g.isNew { for d in g.docs { print("doc:", d.name, "|", d.title, "|", d.doc_url) } }
        exit(phase == .idle && errorText.isEmpty ? 0 : 1)
    }

    // MARK: 通知

    private func notifyNewRecordings(count: Int) {
        guard canNotify, count > 0 else { return }
        let c = UNMutableNotificationContent()
        c.title = "发现 \(count) 场新录音"
        c.body = "已从 \(deviceName.isEmpty ? "录音设备" : deviceName) 导入，可以拔出设备。"
        c.categoryIdentifier = "NEW_RECORDINGS"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func notifyDone() {
        let fresh = groups.filter(\.isNew)
        let docs = fresh.flatMap(\.docs)
        guard canNotify, let first = docs.first else { return }
        let c = UNMutableNotificationContent()
        c.title = docs.count > 1 ? "已生成 \(docs.count) 篇飞书文档" : "飞书文档已生成"
        let topics = docs.prefix(2).map { $0.title.split(separator: "｜").last.map(String.init) ?? $0.title }
        c.body = topics.joined(separator: "、") + (docs.count > 2 ? "等" : "") + "。点按打开。"
        c.userInfo = ["url": first.doc_url, "group": fresh.first?.id ?? ""]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

extension AppModel: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let url = response.notification.request.content.userInfo["url"] as? String
        await MainActor.run {
            if action == "PROCESS" { self.startRun() }
            else if url != nil { self.openAllNew() }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}

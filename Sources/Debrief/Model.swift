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

struct RunResult: Identifiable {
    let id = UUID()
    let groupTitle: String
    let kind: String
    let title: String
    let docURL: String
}

enum Phase: Equatable { case idle, running, finished, failed }

/// 场景：决定一段录音要产出什么。可以单选，也可以都选。
struct Scenario: Identifiable, Hashable {
    let id: String
    let name: String
    let icon: String
    let blurb: String

    static let all = [
        Scenario(id: "meeting", name: "会议", icon: "person.2.fill", blurb: "纪要、决策和待办"),
        Scenario(id: "customer", name: "客户现场", icon: "building.2.fill", blurb: "整理成产品需求"),
    ]
}

@MainActor
final class AppModel: NSObject, ObservableObject {
    static let shared = AppModel()
    private let defaults = UserDefaults.standard

    // 设备与录音
    @Published var device: DeviceState = .disconnected
    @Published var groups: [RecordingGroup] = []
    @Published var templates: [TemplateInfo] = []
    @Published var selected: Set<String> = []

    // 场景、方式（记住上次选择）
    @Published var scenarios: Set<String> { didSet { defaults.set(scenarios.sorted().joined(separator: ","), forKey: "scenarios") } }
    @Published var chosenTemplate: [String: String] { didSet { defaults.set(chosenTemplate, forKey: "chosenTemplate") } }
    @Published var asr: String { didSet { defaults.set(asr, forKey: "asr") } }
    @Published var engine: String { didSet { defaults.set(engine, forKey: "engine") } }
    @Published var note = ""

    // 运行状态
    @Published var phase: Phase = .idle
    @Published var stages: [StageRow] = []
    @Published var runningTitle = ""
    @Published var queueText = ""
    @Published var results: [RunResult] = []
    @Published var minuteURL = ""
    @Published var errorText = ""

    private var queue: [RecordingGroup] = []
    private var queueTotal = 0
    private var process: Process?
    private var volumeURL: URL?
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    override init() {
        Self.migrateLegacySettings()
        let d = UserDefaults.standard
        let saved = (d.string(forKey: "scenarios") ?? "meeting").split(separator: ",").map(String.init)
        scenarios = Set(saved.filter { id in Scenario.all.contains { $0.id == id } })
        chosenTemplate = (d.dictionary(forKey: "chosenTemplate") as? [String: String]) ?? [:]
        asr = d.string(forKey: "asr") ?? "feishu"
        engine = d.string(forKey: "engine") ?? "codex"
        super.init()
    }

    /// 改名前的 App 标识是 local.mini2s.menubar。首次以 Debrief 启动时把旧设置拷过来，只做一次。
    private static func migrateLegacySettings() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromMini2S"),
              let old = UserDefaults(suiteName: "local.mini2s.menubar") else { return }
        let keys = ["scenarios", "chosenTemplate", "asr", "engine", "template", "folderToken",
                    "codexModel", "codexEffort", "localURL", "localModel", "whisperModel",
                    "cleanupDevice", "batteryDeviceName"]
        for key in keys where d.object(forKey: key) == nil {
            if let value = old.object(forKey: key) { d.set(value, forKey: key) }
        }
        d.set(true, forKey: "migratedFromMini2S")
    }

    private func setting(_ key: String, _ fallback: String) -> String {
        let v = defaults.string(forKey: key) ?? ""
        return v.isEmpty ? fallback : v
    }

    // MARK: 启动

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(volumeChanged), name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumeChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        if canNotify, Snapshot.directory == nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            let process = UNNotificationAction(identifier: "PROCESS", title: "开始处理", options: [])
            center.setNotificationCategories([
                UNNotificationCategory(identifier: "NEW_RECORDINGS", actions: [process], intentIdentifiers: [])
            ])
        }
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

    /// Mini 2S 挂载后卷名是 "NO NAME"，不可靠；按设备介质名 "Mic Tx" 或录音文件夹命名识别。
    private func isMini2S(_ url: URL) -> Bool {
        if let session = DASessionCreate(kCFAllocatorDefault),
           let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
           let desc = DADiskCopyDescription(disk) as? [String: Any],
           let media = desc[kDADiskDescriptionMediaNameKey as String] as? String,
           media.localizedCaseInsensitiveContains("Mic Tx") {
            return true
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.contains { $0.range(of: #"^TX_MIC\d+_\d{8}_\d{6}$"#, options: .regularExpression) != nil }
    }

    func checkVolumes(notify: Bool) async {
        let vols = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let found = vols.first { $0.path.hasPrefix("/Volumes/") && isMini2S($0) }
        guard let vol = found else {
            volumeURL = nil
            device = .disconnected
            return
        }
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
        selected = selected.intersection(Set(groups.map(\.id)))
        if selected.isEmpty, phase == .idle {
            selected = Set(groups.filter { !$0.isDone }.map(\.id))
        }
    }

    // MARK: 场景与模板

    func templates(for scenario: String) -> [TemplateInfo] {
        templates.filter { ($0.scenario ?? "meeting") == scenario }
    }

    func template(for scenario: String) -> TemplateInfo? {
        let list = templates(for: scenario)
        return list.first { $0.id == chosenTemplate[scenario] } ?? list.first
    }

    func toggle(_ scenario: String) {
        if scenarios.contains(scenario) { scenarios.remove(scenario) } else { scenarios.insert(scenario) }
    }

    /// 本次要生成的文档模板（按场景顺序）
    var activeTemplates: [TemplateInfo] {
        Scenario.all.filter { scenarios.contains($0.id) }.compactMap { template(for: $0.id) }
    }

    var docsPerRecording: Int { engine == "none" ? 1 : activeTemplates.count }
    var docCount: Int { selected.count * docsPerRecording }
    var canStart: Bool { !selected.isEmpty && docsPerRecording > 0 && phase != .running }

    // MARK: 运行流水线

    func startRun() {
        guard canStart else { return }
        queue = groups.filter { selected.contains($0.id) }.sorted { $0.start < $1.start }
        queueTotal = queue.count
        results = []
        minuteURL = ""
        errorText = ""
        phase = .running
        runNext()
    }

    private func runNext() {
        guard !queue.isEmpty else {
            phase = .finished
            note = ""
            Task { await refresh() }
            notifyDone()
            return
        }
        let g = queue.removeFirst()
        let tpls = activeTemplates
        runningTitle = g.title
        queueText = queueTotal > 1 ? "\(queueTotal - queue.count) / \(queueTotal)" : ""
        var rows = [StageRow(id: "merge", name: "合并片段")]
        if asr == "feishu" { rows.append(StageRow(id: "upload", name: "上传到飞书")) }
        rows.append(StageRow(id: "transcribe", name: asr == "feishu" ? "妙记转写" : "本地转写"))
        if engine == "none" {
            rows.append(StageRow(id: "doc:transcript", name: "写入逐字稿文档"))
        } else {
            rows += tpls.map { StageRow(id: "doc:\($0.id)", name: "生成\($0.name)") }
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
                if state == "done", let url = ev.doc_url {
                    let kind = self.stages[i].name.replacingOccurrences(of: "生成", with: "")
                        .replacingOccurrences(of: "写入", with: "")
                    self.results.append(RunResult(groupTitle: g.title, kind: kind,
                                                  title: ev.title ?? g.title, docURL: url))
                }
            }
            if ev.done == true {
                finished = true
                if let m = ev.minute_url, !m.isEmpty { self.minuteURL = m }
            }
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
        Task { await refresh() }
    }

    func cancel() {
        process?.terminate()
        process = nil
        queue = []
        phase = .idle
        Task { await refresh() }
    }

    func dismissResult() {
        phase = .idle
        results = []
        errorText = ""
        Task { await refresh() }
    }

    func retry() {
        phase = .idle
        startRun()
    }

    func open(_ urlString: String?) {
        guard let s = urlString, let url = URL(string: s) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 调试用：`Debrief --autorun [--no-publish]` 按当前设置处理所有未完成的录音，把进度打印到终端后退出。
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
        print("phase:", phase, "error:", errorText)
        for r in results { print("doc:", r.kind, "|", r.title, "|", r.docURL) }
        if !minuteURL.isEmpty { print("minute:", minuteURL) }
        exit(phase == .finished ? 0 : 1)
    }

    // MARK: 通知

    private func notifyNewRecordings(count: Int) {
        guard canNotify, count > 0 else { return }
        let c = UNMutableNotificationContent()
        c.title = "发现 \(count) 场新录音"
        c.body = "已从 Mini 2S 导入，可以拔出设备。点「开始处理」按上次的方式生成飞书文档。"
        c.categoryIdentifier = "NEW_RECORDINGS"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func notifyDone() {
        guard canNotify, let last = results.last else { return }
        let c = UNMutableNotificationContent()
        c.title = results.count > 1 ? "已生成 \(results.count) 篇飞书文档" : "飞书文档已生成"
        c.body = results.map(\.title).joined(separator: "\n")
        c.userInfo = ["url": last.docURL]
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
            else if let url { self.open(url) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}

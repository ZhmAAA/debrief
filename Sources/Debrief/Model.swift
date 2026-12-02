import AppKit
import DiskArbitration
import ServiceManagement
import SwiftUI
import UserNotifications

enum DeviceState: Equatable {
    case disconnected
    case importing
    case connected(newCount: Int, total: Int)
    /// 设备插着，但导入出了问题（读不到、部分文件失败、文件认不出来）
    case attention(String)
}

/// 菜单栏图标动画的帧号。单独放在一个对象里：放在 AppModel 上的话，
/// 处理期间整个面板和设置窗口会跟着每秒重绘 8 次。
@MainActor
final class IconAnimator: ObservableObject {
    static let shared = IconAnimator()
    @Published var frame = 0
    @Published var running = false
}

/// 一批里没处理完的一场录音
struct BatchFailure: Identifiable {
    var id: String { group.id }
    let group: RecordingGroup
    let message: String
    /// 没有说话内容：重试也没用，不算进“重试”
    let silent: Bool
    let stages: [StageRow]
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
    @Published var device: DeviceState = .disconnected {
        didSet { BatteryMonitor.shared.setActive(device != .disconnected) }
    }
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
    @Published var asr: String { didSet { defaults.set(asr, forKey: "asr"); recheckHealth() } }
    @Published var engine: String { didSet { defaults.set(engine, forKey: "engine"); recheckHealth() } }
    @Published var note = ""

    /// 依赖检查结果（按当前选的转写、整理方式）
    @Published var health: Health?
    /// 订阅用量（Codex、Cursor…），按订阅 id 存
    @Published var usage: [String: ServiceUsage] = [:]
    /// 正在查的订阅：同一个订阅不同时查两次
    private var usageLoading: Set<String> = []
    /// 首次使用时在面板里问一次要不要开机自动启动
    @Published var showLoginPrompt = false
    /// 插上设备、导入完成后，按上次选的场景和方式自动生成
    var autoProcess: Bool { defaults.bool(forKey: "autoProcess") }

    // 运行状态
    @Published var phase: Phase = .idle
    @Published var stages: [StageRow] = []
    @Published var runningGroup: RecordingGroup?
    @Published var queueIndex = 0
    @Published var queueTotal = 0
    @Published var nextGroup: RecordingGroup?
    @Published var errorText = ""
    /// 这一批生成的文档、没处理完的录音
    @Published var batchDocs: [DocInfo] = []
    @Published var batchFailures: [BatchFailure] = []
    /// 这一批里已经处理完的场数（用于失败时的说明）
    @Published var batchDone = 0

    // 设置窗口
    @Published var stats: Stats?
    @Published var account: AccountInfo?
    @Published var avatar: NSImage?
    @Published var editing: TemplateDraft? { didSet { if editing == nil { templateError = nil } } }
    @Published var templateError: String?

    private var queue: [RecordingGroup] = []
    private var process: Process?
    private var volumeURL: URL?
    /// 现在插着的录音设备（可能不止一个），右键“在访达中显示设备上的文件”用
    @Published var recorderVolumes: [URL] = []
    /// 已经导入过、还插着的设备（按挂载路径）。再插上一支时只导入新插的那支。
    private var importedVolumes: Set<String> = []
    private var mediaName = ""
    private var iconTimer: Timer?
    /// 处理期间阻止 Mac 休眠（合盖除外），长会议等妙记时不会断
    private var activity: NSObjectProtocol?
    /// 已经生成过、又被用户选中的录音：重新生成，而不是跳过
    private var forceGroups: Set<String> = []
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
        // “今天 / 昨天”和“更早的录音”是按当天日期算的：过了零点、或者 Mac 睡过夜醒来，
        // 列表没变化就不会重画，会一直显示昨天的“今天”。这两个时刻主动刷新一次。
        nc.addObserver(self, selector: #selector(dayMayHaveChanged), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(dayMayHaveChanged),
                                               name: .NSCalendarDayChanged, object: nil)
        // 退出 App 时把正在跑的流程停掉（流程会把状态记成“已取消”，下次可以接着做）
        NotificationCenter.default.addObserver(self, selector: #selector(appWillTerminate),
                                               name: NSApplication.willTerminateNotification, object: nil)
        if canNotify, !Self.isHeadless {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            let process = UNNotificationAction(identifier: "PROCESS", title: "开始处理", options: [])
            let retry = UNNotificationAction(identifier: "RETRY", title: "重试", options: [])
            center.setNotificationCategories([
                UNNotificationCategory(identifier: "NEW_RECORDINGS", actions: [process], intentIdentifiers: []),
                UNNotificationCategory(identifier: "FAILED", actions: [retry], intentIdentifiers: []),
            ])
        }
        showLoginPrompt = !Self.isHeadless && !defaults.bool(forKey: "loginPromptShown")
            && SMAppService.mainApp.status != .enabled
        Task {
            await refresh()
            await checkHealth()
            await checkVolumes(notify: false)
            if let dir = Snapshot.directory { await Snapshot.run(model: self, dir: dir) }
            if CommandLine.arguments.contains("--autorun") { await autorun() }
        }
    }

    @objc private nonisolated func volumeChanged(_ n: Notification) {
        Task { @MainActor in await self.checkVolumes(notify: true) }
    }

    @objc private nonisolated func dayMayHaveChanged(_ n: Notification) {
        Task { @MainActor in await self.refresh() }
    }

    @objc private nonisolated func appWillTerminate(_ n: Notification) {
        MainActor.assumeIsolated { process?.terminate() }
    }

    // MARK: 识别设备

    /// 找出所有插着的录音设备。在后台线程里做：要读每个卷的信息，有时还要列目录，
    /// 放在主线程上会卡住面板。只看本机的卷，不碰网络盘（慢、可能弹权限提示）。
    private nonisolated static func scanRecorders() -> [(url: URL, media: String)] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsBrowsableKey]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        var found: [(url: URL, media: String)] = []
        for v in vols where v.path.hasPrefix("/Volumes/") {
            let values = try? v.resourceValues(forKeys: Set(keys))
            if values?.volumeIsLocal == false { continue }
            if let name = recorderMediaName(v) { found.append((v, name)) }
        }
        return found
    }

    /// 卷名是 "NO NAME"，不可靠；按设备介质名或录音文件夹命名识别。返回介质名（识别不到为 nil）。
    private nonisolated static func recorderMediaName(_ url: URL) -> String? {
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
        // 双发一收充电盒同时连着两支发射器时会挂上两个卷：每一个都要导入，不能只导第一个
        let found = await Task.detached(priority: .userInitiated) { Self.scanRecorders() }.value
        importedVolumes.formIntersection(found.map(\.url.path))  // 拔掉的设备下次插上要重新导入
        recorderVolumes = found.map(\.url)
        guard let first = found.first else {
            volumeURL = nil
            device = .disconnected
            return
        }
        // DiskArbitration 报的介质名形如 "Wireless Mic Tx Media"，去掉末尾的 Media
        mediaName = first.media.replacingOccurrences(of: #"\s+Media$"#, with: "", options: .regularExpression)
        if found.count > 1 { mediaName += " 等 \(found.count) 个设备" }
        updateDeviceName()
        let pending = found.map(\.url).filter { !importedVolumes.contains($0.path) }
        if pending.isEmpty, device != .disconnected { return }
        volumeURL = first.url
        device = .importing
        var imported = 0, total = 0, unknown = 0
        var errors: [String] = []
        var fatal: String?
        for vol in pending {
            var args = ["import", "--volume", vol.path]
            if defaults.bool(forKey: "cleanupDevice") { args += ["--cleanup-days", "7"] }
            let res = try? await Core.decode(ImportOutput.self, args)
            guard FileManager.default.fileExists(atPath: vol.path) else { continue }  // 导入途中被拔掉
            importedVolumes.insert(vol.path)
            if let err = res?.error ?? (res == nil ? "导入失败，请重新插上设备" : nil) {
                fatal = fatal ?? err
                continue
            }
            imported += res?.imported ?? 0
            total += res?.total ?? 0
            unknown += res?.unknown ?? 0
            errors += res?.errors ?? []
        }
        await refresh()
        // 导入途中设备都被拔掉：卸载事件已经把状态改成“未连接”，不要再覆盖成“已连接”
        guard volumeURL != nil, found.contains(where: { FileManager.default.fileExists(atPath: $0.url.path) })
        else { return }
        if let err = fatal {
            device = .attention(err)
        } else if !errors.isEmpty {
            device = .attention("有 \(errors.count) 个文件没导入：\(errors[0])")
        } else if total == 0, unknown > 0 {
            device = .attention("设备里有 \(unknown) 个录音文件认不出来")
        } else {
            device = .connected(newCount: imported, total: total)
        }
        if imported > 0 {
            let fresh = groups.filter(\.needsWork).map(\.id)
            if phase != .running { selected = Set(fresh) }
            guard notify else { return }
            // 打开了“插上后自动生成”：导入完就按上次的场景和方式开始，不用点
            if autoProcess, phase == .idle, !fresh.isEmpty {
                await checkHealth()
                if canStart {
                    notifyNewRecordings(count: fresh.count, started: true)
                    startRun()
                    return
                }
                let why = healthProblems.first.map { "\($0.name)：\($0.fix)" }
                    ?? (docsPerRecording == 0 ? "面板里还没选场景" : nil)
                notifyNewRecordings(count: fresh.count, blocked: why)
                return
            }
            notifyNewRecordings(count: fresh.count)
        }
    }

    // MARK: 依赖检查

    var healthProblems: [HealthItem] { health?.problems ?? [] }

    func checkHealth() async {
        let args = ["doctor", "--asr", asr, "--engine", engine,
                    "--local-url", setting("localURL", "http://localhost:11434/v1"),
                    "--whisper-model", setting("whisperModel", "")]
        if let h = try? await Core.decode(Health.self, args) { health = h }
        await loadUsage()
    }

    /// 查订阅用量（已用多少、什么时候重置、积分余额）。流程脚本缓存 5 分钟；fresh 跳过缓存。
    /// ids 为 nil 时只查面板要用的：设置里打开的订阅，加上整理正在用的那个。
    /// 正在查的订阅跳过，查完的结果自然会更新上来。
    func loadUsage(_ ids: [String]? = nil, fresh: Bool = false) async {
        if Snapshot.directory != nil, !usage.isEmpty { return }
        let off = UsageService.hidden(setting(UsageService.hiddenKey, ""))
        let wanted = (ids ?? UsageService.all.map(\.id).filter { !off.contains($0) || $0 == engine })
            .filter { !usageLoading.contains($0) }
        guard !wanted.isEmpty else { return }
        usageLoading.formUnion(wanted)
        defer { usageLoading.subtract(wanted) }
        await withTaskGroup(of: (String, ServiceUsage?).self) { group in
            for id in wanted {
                group.addTask {
                    (id, try? await Core.decode(ServiceUsage.self, ["usage", "--service", id] + (fresh ? ["--fresh"] : [])))
                }
            }
            for await (id, u) in group { if let u { usage[id] = u } }
        }
    }

    /// 打开面板时：先显示上次的结果，同时在后台重新查一次（不用缓存，大约 3 秒，不消耗额度）
    func panelOpened() {
        Task { await loadUsage(fresh: true) }
    }

    /// 面板里显示的用量：设置里打开的订阅；关掉了，但整理用的是它而且快用完时照样显示
    func panelUsage(hidden: Set<String>) -> [ServiceUsage] {
        UsageService.all.compactMap { s in
            guard let u = usage[s.id], u.ok else { return nil }
            if !hidden.contains(s.id) { return u }
            return s.id == engine && u.level != .normal ? u : nil
        }
    }

    /// 整理用的 Codex / Cursor 额度用完了：说清楚现在整理会失败、怎么办
    var engineBlockedText: String? {
        guard let u = usage[engine], u.ok, u.level == .out else { return nil }
        // Codex 用完就不能用；Cursor 有的模型（比如 Auto）可能还能接着用
        let fail = engine == "codex" ? "会失败" : "可能会失败"
        return "\(u.info.name) 额度用完了，重置前用它整理\(fail)，可以先把“整理”换成别的方式。"
    }

    private func recheckHealth() {
        Task { await checkHealth() }
    }

    /// 面板里的“生成”按钮、通知里的“开始处理”：先检查一遍依赖，没问题才开始
    func requestRun() {
        guard phase != .running else { return }
        Task {
            await checkHealth()
            if canStart { startRun() }
        }
    }

    // MARK: 开机自动启动

    /// 打开或关闭登录时启动。返回需要告诉用户的话（比如要去系统设置里允许），没有就是 nil。
    @discardableResult
    func setLaunchAtLogin(_ on: Bool) -> String? {
        var failure: String?
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            failure = error.localizedDescription
        }
        switch SMAppService.mainApp.status {
        case .enabled where on: return nil
        case .notRegistered where !on: return nil
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            return "需要在“系统设置 › 通用 › 登录项”里允许 Debrief"
        default:
            return failure.map { "没设置成功：\($0)" } ?? (on ? "没设置成功，请稍后再试" : nil)
        }
    }

    func answerLoginPrompt(enable: Bool) {
        defaults.set(true, forKey: "loginPromptShown")
        showLoginPrompt = false
        if enable { setLaunchAtLogin(true) }
    }

    func refresh() async {
        guard let out = try? await Core.decode(ListOutput.self, ["list"]) else { return }
        groups = out.groups
        templates = out.templates
        scenes = scenes.intersection(Set(enabledTemplates.map(\.id)))
        selected = selected.intersection(Set(groups.map(\.id)))
        if selected.isEmpty, phase == .idle {
            selected = Set(groups.filter(\.needsWork).map(\.id))
        }
    }

    // MARK: 录音列表（未处理的全显示；最近 7 天已生成的置灰；更早的收起）

    private var cutoff: Date { Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast }

    var visibleGroups: [RecordingGroup] {
        groups.filter { $0.needsWork || $0.isNew || $0.startDate >= cutoff || showOlder }
    }

    var olderCount: Int { groups.filter { !$0.needsWork && !$0.isNew && $0.startDate < cutoff }.count }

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

    // MARK: 在访达中显示

    /// 本机录音库里这场录音的片段：打开访达并选中它们
    func revealLocal(_ g: RecordingGroup) {
        Task {
            let res = try? await Core.decode(Located.self, ["locate", "--group", g.id])
            let urls = (res?.local ?? []).map { URL(fileURLWithPath: $0) }
            if urls.isEmpty {
                let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Debrief/recordings")
                explain("本机没有找到这场录音的文件", "可能已经被手动删除或移动。已打开本地录音库。")
                NSWorkspace.shared.open(folder)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        }
    }

    /// 插着的设备上，这场录音对应的原始文件
    func revealOnDevice(_ g: RecordingGroup) {
        let vols = recorderVolumes
        Task {
            var args = ["locate", "--group", g.id]
            for v in vols { args += ["--volume", v.path] }
            let res = try? await Core.decode(Located.self, args)
            let urls = (res?.device ?? []).map { URL(fileURLWithPath: $0) }
            if urls.isEmpty {
                explain("设备上没有这场录音",
                        "可能已经从设备上清理掉了，或者是从另一台设备导入的。本机的文件还在，可以用“在访达中显示本机文件”。")
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        }
    }

    private func explain(_ title: String, _ text: String) {
        guard !Self.isHeadless else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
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
    var canStart: Bool { !selected.isEmpty && docsPerRecording > 0 && phase != .running && healthProblems.isEmpty }

    var buttonTitle: String {
        if !healthProblems.isEmpty { return "先解决上面的问题" }
        if selected.isEmpty { return "先选一段录音" }
        if docsPerRecording == 0 { return "先选一个场景" }
        if engine == "none" { return docCount > 1 ? "生成 \(docCount) 篇逐字稿" : "生成逐字稿文档" }
        return docCount > 1 ? "生成 \(docCount) 篇飞书文档" : "生成飞书文档"
    }

    var hint: String {
        var parts = [asr == "feishu" ? "音频上传到飞书妙记" : "音频不出本机"]
        if engine == "codex" { parts.append("逐字稿交给 Codex 整理") }
        if engine == "cursor" { parts.append("逐字稿交给 Cursor 整理") }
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
        // 已经生成过、又被选中的：用户想重新生成，告诉流程别跳过
        forceGroups = Set(queue.filter(\.isDone).map(\.id))
        queueTotal = queue.count
        queueIndex = 0
        errorText = ""
        batchDocs = []
        batchFailures = []
        batchDone = 0
        phase = .running
        startIconAnimation()
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated], reason: "Debrief 正在处理录音")
        }
        runNext()
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }

    /// 一场录音没处理完：记下来，接着处理下一场
    private func recordFailure(_ g: RecordingGroup, _ message: String, silent: Bool, stage: String?) {
        if let i = stages.firstIndex(where: { $0.id == stage ?? "" || $0.status == .running }) {
            stages[i].status = .failed
        }
        batchFailures.append(BatchFailure(group: g, message: message, silent: silent, stages: stages))
    }

    /// 整批结束：全部成功就回到列表；有没处理完的，停在失败页说明情况
    private func finishBatch() {
        stopIconAnimation()
        endActivity()
        process = nil
        let retryable = batchFailures.filter { !$0.silent }
        if batchFailures.isEmpty {
            phase = .idle
            note = ""
            selected = []
        } else {
            let first = retryable.first ?? batchFailures[0]
            runningGroup = first.group
            stages = first.stages
            nextGroup = nil
            var lines = [first.message]
            let others = batchFailures.count - 1
            if others > 0 { lines.append("另有 \(others) 场没处理完。") }
            if batchDone > 0 { lines.append("其余 \(batchDone) 场已生成文档。") }
            errorText = lines.joined(separator: "\n")
            selected = Set(retryable.map(\.group.id))
            phase = .failed
        }
        let docs = batchDocs
        let failures = batchFailures
        Task {
            await refresh()
            notifyBatch(docs: docs, failures: failures)
            // 刚用掉一些，额度重新查一次
            if UsageService.all.contains(where: { $0.id == engine }) { await loadUsage([engine], fresh: true) }
        }
    }

    private func runNext() {
        guard !queue.isEmpty else {
            finishBatch()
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
                    "--codex-model", setting("codexModel", ""),
                    "--codex-effort", setting("codexEffort", "medium"),
                    "--cursor-model", setting("cursorModel", ""),
                    "--local-url", setting("localURL", "http://localhost:11434/v1"),
                    "--local-model", setting("localModel", "qwen3:8b"),
                    "--whisper-model", setting("whisperModel", ""),
                    "--whisper-lang", setting("whisperLang", "zh")]
        // 用 --note=… 一起传：补充说明以“-”开头时不会被当成另一个参数
        if !note.isEmpty { args.append("--note=\(note)") }
        let folder = setting("folderToken", "")
        if !folder.isEmpty { args += ["--folder-token", folder] }
        if CommandLine.arguments.contains("--no-publish") { args.append("--no-publish") }
        if forceGroups.contains(g.id) { args.append("--force") }

        var finished = false
        process = Core.stream(args, onEvent: { [weak self] ev in
            guard let self, self.runningGroup?.id == g.id else { return }
            if let stage = ev.stage, let state = ev.state,
               let i = self.stages.firstIndex(where: { $0.id == stage }) {
                switch state {
                case "start", "progress": self.stages[i].status = .running
                case "done": self.stages[i].status = .done
                case "skip": self.stages[i].status = .skipped
                default: break
                }
                if let msg = ev.msg { self.stages[i].detail = msg }
                // 这一批新生成的文档（跳过的不算），完成后通知里只打开这些
                if state == "done", stage.hasPrefix("doc:"), let url = ev.doc_url {
                    let tid = String(stage.dropFirst(4))
                    let name = self.templates.first { $0.id == tid }?.name ?? "逐字稿"
                    self.batchDocs.append(DocInfo(template: tid, name: name, title: ev.title ?? name, doc_url: url))
                }
            }
            if ev.done == true {
                finished = true
                self.batchDone += 1
            }
            if let err = ev.error, ev.cancelled != true {
                finished = true
                self.recordFailure(g, err, silent: ev.silent == true, stage: ev.stage)
            }
        }, onExit: { [weak self] code, stderr in
            guard let self, self.phase == .running, self.runningGroup?.id == g.id else { return }
            if !finished {
                let why = stderr.isEmpty ? "流程意外退出（\(code)）" : "流程意外退出：\(stderr)"
                self.recordFailure(g, why, silent: false, stage: nil)
            }
            self.runNext()
        })
        if process == nil {
            recordFailure(g, "无法启动处理流程（找不到 /usr/bin/python3，请先安装 Xcode 命令行工具）",
                          silent: false, stage: nil)
            queue = []
            finishBatch()
        }
    }

    func cancel() {
        process?.terminate()  // 流程收到后会停掉自己的子进程，并把这场录音记成“已取消”
        process = nil
        queue = []
        phase = .idle
        stopIconAnimation()
        endActivity()
        Task { await refresh() }
    }

    func dismissFailure() {
        phase = .idle
        errorText = ""
        batchFailures = []
        Task { await refresh() }
    }

    /// 只重试没处理完的那几场（不含没有说话内容的），已经成功的不会再跑
    func retry() {
        let ids = Set(batchFailures.filter { !$0.silent }.map(\.group.id))
        guard !ids.isEmpty else { dismissFailure(); return }
        phase = .idle
        selected = ids
        startRun()
    }

    /// 失败页里“没有说话内容”的录音：一键从列表移除
    func hideSilentFailures() {
        let silent = batchFailures.filter(\.silent)
        dismissFailure()
        for f in silent {
            if let g = groups.first(where: { $0.id == f.group.id }) { hide(g) }
        }
    }

    // MARK: 菜单栏图标动画（处理中三根竖条跳动）

    private func startIconAnimation() {
        iconTimer?.invalidate()
        IconAnimator.shared.running = true
        iconTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
            Task { @MainActor in IconAnimator.shared.frame += 1 }
        }
    }

    private func stopIconAnimation() {
        iconTimer?.invalidate()
        iconTimer = nil
        IconAnimator.shared.running = false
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

    /// 保存模板。保存失败时编辑框不关，并说明原因（之前失败也会直接关掉，改的内容就丢了）。
    func save(_ d: TemplateDraft) async {
        templateError = nil
        let payload: [String: String] = ["id": d.id, "name": d.name, "desc": d.desc,
                                         "doc_title": d.docTitle, "prompt": d.prompt, "icon": d.icon]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        let out = try? await Core.run(["template", "save"], input: data)
        let result = out.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard result?["ok"] as? Bool == true else {
            templateError = (result?["error"] as? String) ?? "没保存成功，请再试一次"
            return
        }
        editing = nil
        await refresh()
    }

    /// 模板标题里写了不认识的占位符：提醒一下（会原样出现在文档标题里，不会报错）
    func unknownPlaceholders(in title: String) -> [String] {
        let re = try? NSRegularExpression(pattern: #"\{([^{}]+)\}"#)
        let ns = title as NSString
        return (re?.matches(in: title, range: NSRange(location: 0, length: ns.length)) ?? [])
            .map { ns.substring(with: $0.range(at: 1)) }
            .filter { $0 != "date" && $0 != "topic" }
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

    private func notifyNewRecordings(count: Int, started: Bool = false, blocked: String? = nil) {
        guard canNotify, !Self.isHeadless, count > 0 else { return }
        let c = UNMutableNotificationContent()
        let source = deviceName.isEmpty ? "录音设备" : deviceName
        c.title = "发现 \(count) 场新录音"
        if started {
            c.body = "已从 \(source) 导入，正在自动生成飞书文档。可以拔出设备。"
        } else if let blocked {
            c.body = "已导入，但还不能自动生成：\(blocked)"
        } else {
            c.body = "已从 \(source) 导入，可以拔出设备。"
            c.categoryIdentifier = "NEW_RECORDINGS"
        }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// 一批处理完：有新文档就通知“已生成”，点开只打开这一批的文档；有没处理完的，说明原因并给“重试”
    private func notifyBatch(docs: [DocInfo], failures: [BatchFailure]) {
        guard canNotify, !Self.isHeadless, !(docs.isEmpty && failures.isEmpty) else { return }
        let c = UNMutableNotificationContent()
        let retryable = failures.filter { !$0.silent }
        if !docs.isEmpty {
            c.title = docs.count > 1 ? "已生成 \(docs.count) 篇飞书文档" : "飞书文档已生成"
            let topics = docs.prefix(2).map { $0.title.split(separator: "｜").last.map(String.init) ?? $0.title }
            var body = topics.joined(separator: "、") + (docs.count > 2 ? "等" : "") + "。点按打开。"
            if !failures.isEmpty { body += "另有 \(failures.count) 场没处理完。" }
            c.body = body
            c.userInfo = ["urls": docs.map(\.doc_url)]
        } else if !retryable.isEmpty {
            c.title = retryable.count > 1 ? "有 \(retryable.count) 场录音没处理完" : "录音没处理完"
            c.body = retryable[0].message
            c.categoryIdentifier = "FAILED"
        } else {
            c.title = "录音里没有说话内容"
            c.body = "没有生成文档。可以在面板里把这场录音从列表移除。"
        }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// 点开“已生成”通知：打开这一批的文档，对应录音的蓝点消掉
    func openBatchDocs(_ urls: [String]) {
        for u in urls.prefix(6) { open(u) }
        let set = Set(urls)
        for g in groups where g.isNew && g.docs.contains(where: { set.contains($0.doc_url) }) {
            markOpened(g)
        }
    }
}

extension AppModel: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let urls = response.notification.request.content.userInfo["urls"] as? [String] ?? []
        await MainActor.run {
            switch action {
            case "PROCESS": self.requestRun()
            case "RETRY": if self.phase == .failed { self.retry() }
            default: if !urls.isEmpty { self.openBatchDocs(urls) }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}

import Foundation

// MARK: - 与 core/debrief.py 对应的数据结构

struct Segment: Codable, Hashable {
    let name: String
    let duration: Double
}

struct DocInfo: Codable, Hashable, Identifiable {
    let template: String
    let name: String
    let title: String
    let doc_url: String
    var id: String { template }
}

struct JobInfo: Codable, Hashable {
    let status: String?
    let title: String?
    let doc_url: String?
    let minute_url: String?
    let error: String?
    let docs: [String: DocInfo]?
    let opened: Bool?
    let finished: String?

    /// 已生成的文档（兼容早期只有 doc_url 的记录）
    var allDocs: [DocInfo] {
        if let docs, !docs.isEmpty { return docs.values.sorted { $0.name < $1.name } }
        if let doc_url, let title { return [DocInfo(template: "doc", name: "文档", title: title, doc_url: doc_url)] }
        return []
    }
}

struct RecordingGroup: Codable, Identifiable, Hashable {
    let id: String
    let start: String
    let duration: Double
    let duration_text: String
    let segments: [Segment]
    let job: JobInfo?

    private static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    var startDate: Date { Self.isoFormatter.date(from: start) ?? .distantPast }

    var title: String {
        let cal = Calendar.current
        let d = startDate
        let time = Self.timeFormatter.string(from: d)
        if cal.isDateInToday(d) { return "今天 \(time)" }
        if cal.isDateInYesterday(d) { return "昨天 \(time)" }
        return Self.dayFormatter.string(from: d)
    }

    private var status: String { job?.status ?? "" }
    /// 已经生成过的文档。不管这次处理成没成功都显示，失败时之前的文档不会消失。
    var docs: [DocInfo] { job?.allDocs ?? [] }
    var isDone: Bool { status == "done" && !docs.isEmpty }
    /// 处理失败、被取消或被中断（App 退出、Mac 重启），可以接着做
    var isFailed: Bool { ["failed", "cancelled", "interrupted"].contains(status) }
    /// 录音里没有说话内容：不会自动选中，也不会重复上传
    var isSilent: Bool { status == "silent" }
    /// 处理之后又导入了新片段，需要重新生成
    var isChanged: Bool { status == "changed" }
    /// 需要处理：导入后自动选中
    var needsWork: Bool { !isDone && !isSilent }
    /// 刚生成、还没打开过（显示蓝点）
    var isNew: Bool { isDone && job?.opened == false }

    var lengthText: String {
        segments.count > 1 ? "\(segments.count) 段 · \(duration_text)" : duration_text
    }

    var subtitle: String {
        switch status {
        case "failed": return "\(duration_text) · 上次失败，选中后接着处理"
        case "cancelled": return "\(duration_text) · 已取消，选中后接着处理"
        case "interrupted": return "\(duration_text) · 上次被中断，选中后接着处理"
        case "silent": return "\(duration_text) · 没有说话内容"
        case "changed": return "\(lengthText) · 有新片段，需要重新生成"
        default: break
        }
        if isDone { return "\(duration_text) · " + (isNew ? "" : "已生成") + docs.map(\.name).joined(separator: "、") }
        return lengthText
    }
}

struct TemplateInfo: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let desc: String
    let icon: String
    let doc_title: String
    let prompt: String
    let builtin: Bool
    let modified: Bool
    let custom: Bool
}

struct ListOutput: Codable {
    let home: String
    let groups: [RecordingGroup]
    let templates: [TemplateInfo]
}

struct ImportOutput: Codable {
    let imported: Int?
    let skipped: Int?
    let cleaned: Int?
    let total: Int?
    /// 认不出的 wav 文件数（命名不符合设备规则）
    let unknown: Int?
    /// 个别文件拷贝失败的原因
    let errors: [String]?
    /// 整个导入失败（比如设备读不到）
    let error: String?
}

struct SceneCount: Codable, Hashable {
    let id: String
    let name: String
    let count: Int
}

struct Stats: Codable {
    struct Longest: Codable { let duration_text: String; let start: String }
    struct Busiest: Codable { let date: String; let count: Int }
    let since: String
    let days: Int
    let first_use: String?
    let meetings: Int
    let hours: Double
    let active_days: Int
    let avg_minutes: Int
    let month_meetings: Int
    let docs: Int
    let streak_longest: Int
    let streak_current: Int
    let per_day: [String: Double]
    let scenes: [SceneCount]
    let top_weekday: Int?
    let longest: Longest?
    let busiest: Busiest?
    let codex_runs: Int
    let requirements: Int
}

struct AccountInfo: Codable {
    let ok: Bool
    let name: String?
    let avatar: String?
    let error: String?
}

/// locate 子命令：一场录音在本机和设备上的文件
struct Located: Codable {
    let local: [String]?
    let device: [String]?
    let segments: Int?
    let error: String?
}

/// doctor 子命令：这次处理要用到的工具和登录状态
struct HealthItem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let ok: Bool
    let detail: String
    let fix: String
    let required: Bool
}

struct Health: Codable {
    let ok: Bool
    let items: [HealthItem]
    /// 会挡住处理的问题
    var problems: [HealthItem] { items.filter { $0.required && !$0.ok } }
}

/// run 子命令逐行输出的进度事件
struct RunEvent: Codable {
    let stage: String?
    let state: String?
    let msg: String?
    let done: Bool?
    let title: String?
    let doc_url: String?
    let docs: [DocInfo]?
    let minute_url: String?
    let error: String?
    let silent: Bool?
    let cancelled: Bool?
}

// MARK: - 调用 Python 核心

enum Core {
    static var scriptURL: URL {
        if let dev = ProcessInfo.processInfo.environment["DEBRIEF_CORE"] {
            return URL(fileURLWithPath: dev)
        }
        return Bundle.main.resourceURL!.appendingPathComponent("core/debrief.py")
    }

    private static func makeProcess(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [scriptURL.path] + args
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        p.environment = env
        return p
    }

    /// 一次性命令，在后台线程执行，返回 stdout。input 会写入标准输入。
    static func run(_ args: [String], input: Data? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = makeProcess(args)
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = Pipe()
                let inPipe = Pipe()
                if input != nil { p.standardInput = inPipe }
                do {
                    try p.run()
                    if let input {
                        inPipe.fileHandleForWriting.write(input)
                        try? inPipe.fileHandleForWriting.close()
                    }
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: data)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, _ args: [String], input: Data? = nil) async throws -> T {
        let data = try await run(args, input: input)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// 流水线：每行一个 JSON 事件，回调在主线程。返回 Process 以便取消。
    /// onExit 带上退出码和 stderr 的最后几行（脚本崩溃时用来显示真正的原因）。
    static func stream(_ args: [String],
                       onEvent: @escaping (RunEvent) -> Void,
                       onExit: @escaping (Int32, String) -> Void) -> Process? {
        let p = makeProcess(args)
        let pipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = errPipe
        let lock = NSLock()
        var buffer = Data()
        var errTail = Data()

        // 把缓冲里完整的行解析成事件；final 为 true 时连最后一行没换行的也处理
        func drain(final: Bool) {
            lock.lock()
            var lines: [Data] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer.subdata(in: buffer.startIndex..<nl))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            if final, !buffer.isEmpty { lines.append(buffer); buffer.removeAll() }
            lock.unlock()
            for line in lines {
                if let ev = try? JSONDecoder().decode(RunEvent.self, from: line) {
                    DispatchQueue.main.async { onEvent(ev) }
                }
            }
        }

        pipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            lock.lock(); buffer.append(chunk); lock.unlock()
            drain(final: false)
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            lock.lock()
            errTail.append(chunk)
            if errTail.count > 4000 { errTail = errTail.suffix(4000) }  // 只留最后一段，也避免管道写满卡住
            lock.unlock()
        }
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            // 进程退出时管道里可能还有最后一行（往往就是 done 或 error），读完再收尾
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); buffer.append(rest); lock.unlock()
            drain(final: true)
            let errRest = errPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); errTail.append(errRest); let tail = errTail; lock.unlock()
            let text = String(decoding: tail, as: UTF8.self)
                .split(separator: "\n").suffix(3).joined(separator: "\n")
            let code = proc.terminationStatus
            DispatchQueue.main.async { onExit(code, text) }
        }
        do { try p.run() } catch { return nil }
        return p
    }
}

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

    var startDate: Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: start) ?? .distantPast
    }

    var title: String {
        let cal = Calendar.current
        let d = startDate
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        let time = f.string(from: d)
        if cal.isDateInToday(d) { return "今天 \(time)" }
        if cal.isDateInYesterday(d) { return "昨天 \(time)" }
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }

    var docs: [DocInfo] { job?.status == "done" ? (job?.allDocs ?? []) : [] }
    var isDone: Bool { !docs.isEmpty }
    var isFailed: Bool { job?.status == "failed" }
    /// 刚生成、还没打开过（显示蓝点）
    var isNew: Bool { isDone && job?.opened == false }

    var lengthText: String {
        segments.count > 1 ? "\(segments.count) 段 · \(duration_text)" : duration_text
    }

    var subtitle: String {
        if isFailed { return "\(duration_text) · 上次失败，选中后重试" }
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
    let imported: Int
    let skipped: Int
    let cleaned: Int
    let total: Int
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
    static func stream(_ args: [String],
                       onEvent: @escaping (RunEvent) -> Void,
                       onExit: @escaping (Int32) -> Void) -> Process? {
        let p = makeProcess(args)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if let ev = try? JSONDecoder().decode(RunEvent.self, from: line) {
                    DispatchQueue.main.async { onEvent(ev) }
                }
            }
        }
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onExit(proc.terminationStatus) }
        }
        do { try p.run() } catch { return nil }
        return p
    }
}

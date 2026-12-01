import SwiftUI

/// Mini 2S 电量。
///
/// 设备的 USB 端只是 U 盘，不带电量信息；电量只有在它通过蓝牙连上这台电脑时才有
/// （macOS 从蓝牙免提协议拿到，`system_profiler SPBluetoothDataType` 里的
/// `device_batteryLevelMain`）。读系统工具的输出不需要给 App 额外申请蓝牙权限。
/// 设备可以同时插着 USB 又连着蓝牙，所以导入录音时一般也能看到电量。
@MainActor
final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()

    /// 0–100；nil 表示设备没有通过蓝牙连接，读不到。
    @Published var percent: Int?
    @Published var deviceName: String?

    private var timer: Timer?
    private var loading = false

    /// 蓝牙设备名里包含这个关键词就认为是 Mini 2S（实际名字形如 "DJI Mic Mini 2S TX-xxxxxx"）。
    /// 可用 `defaults write local.debrief.menubar batteryDeviceName <关键词>` 修改。
    private var keyword: String {
        UserDefaults.standard.string(forKey: "batteryDeviceName") ?? "Mic Mini"
    }

    /// 只在设备插着时每分钟读一次。电量和蓝牙名只在设备插着时才显示，
    /// 设备不在时一直调用 system_profiler 是白费（以前一天要跑一千多次）。
    func setActive(_ on: Bool) {
        if on {
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.refresh() }
                }
                refresh()
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    /// 面板打开时补读一次（设备刚通过蓝牙连上时不用等一分钟）
    func start() {
        refresh()
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        let keyword = self.keyword
        Task.detached(priority: .utility) {
            let reading = BatteryMonitor.read(keyword: keyword)
            await MainActor.run {
                self.percent = reading?.percent
                self.deviceName = reading?.name
                self.loading = false
            }
        }
    }

    /// 从系统蓝牙信息里找已连接的 Mini 2S，返回名字和电量。约 0.1 秒。
    nonisolated static func read(keyword: String) -> (name: String, percent: Int)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parse(data, keyword: keyword)
    }

    nonisolated static func parse(_ data: Data, keyword: String) -> (name: String, percent: Int)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        for section in sections {
            for entry in section["device_connected"] as? [[String: Any]] ?? [] {
                for (name, value) in entry {
                    guard name.localizedCaseInsensitiveContains(keyword),
                          let info = value as? [String: Any],
                          let text = info["device_batteryLevelMain"] as? String,
                          let n = Int(text.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) else { continue }
                    return (name, min(max(n, 0), 100))
                }
            }
        }
        return nil
    }
}

/// 面板右上角的电量显示。读不到时，如果设备插着就显示一个灰色占位并提示怎么让它出现。
struct BatteryBadge: View {
    @ObservedObject private var monitor = BatteryMonitor.shared
    var showPlaceholder = false

    var body: some View {
        Group {
            if let p = monitor.percent {
                HStack(spacing: 3) {
                    Image(systemName: Self.symbol(for: p))
                        .font(.system(size: 14))
                        .foregroundStyle(p <= 20 ? Color.red : Color.secondary)
                    Text("\(p)%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(p <= 20 ? Color.red : Color.secondary)
                }
                .help("\(monitor.deviceName ?? "Mini 2S") 电量 \(p)%（通过蓝牙读取）")
            } else if showPlaceholder {
                HStack(spacing: 3) {
                    Image(systemName: "battery.0percent").font(.system(size: 14))
                    Text("--").font(.system(size: 11))
                }
                .foregroundStyle(.tertiary)
                .help("电量要通过蓝牙读取：打开 Mini 2S 的蓝牙并连上这台电脑后会显示")
            }
        }
        .onAppear { monitor.start() }
    }

    static func symbol(for percent: Int) -> String {
        switch percent {
        case 88...: return "battery.100percent"
        case 63...: return "battery.75percent"
        case 38...: return "battery.50percent"
        case 13...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }
}

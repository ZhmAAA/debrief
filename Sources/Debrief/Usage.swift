import SwiftUI

// 订阅用量（Codex、Cursor…）：设置 › 服务里每个订阅一行，面板顶部一排小圈。

/// 能看用量的订阅。以后加别的订阅：这里加一项，core/debrief.py 的 usage 子命令里加一个查询函数。
struct UsageService: Identifiable {
    let id: String
    let name: String
    /// 额度用完后正在怎么付 / 用完后会怎么付
    let paying: String
    let payLater: String
    let balanceLabel: String
    /// 余额是美元（不然是积分）
    var dollars = false

    static let all = [
        UsageService(id: "codex", name: "Codex", paying: "正在用积分", payLater: "超出后用积分", balanceLabel: "积分余额"),
        UsageService(id: "cursor", name: "Cursor", paying: "正在按量付费", payLater: "超出后按量付费",
                     balanceLabel: "按量付费余额", dollars: true),
    ]

    static func named(_ id: String?) -> UsageService {
        all.first { $0.id == id } ?? all[0]
    }

    /// 设置里关掉、不在面板里显示的订阅（逗号分隔的 id）
    static let hiddenKey = "panelHiddenUsage"
    static func hidden(_ raw: String) -> Set<String> { Set(raw.split(separator: ",").map(String.init)) }
}

/// usage 子命令的结果：一个订阅这一周期用了多少
struct ServiceUsage: Codable {
    let ok: Bool
    var service: String?
    var used_percent: Double?
    var window_minutes: Int?
    var resets_at: Double?
    var has_credits: Bool?
    var unlimited: Bool?
    var credits_balance: String?
    var plan: String?
    var reached: String?
    var usage_allowed: Bool?
    var error: String?
}

enum UsageLevel { case normal, low, overflow, out }

extension ServiceUsage {
    var info: UsageService { UsageService.named(service) }
    var paid: Bool { has_credits == true || unlimited == true }

    /// normal 主题色；≥90% 橙色；用完了在花积分（按量付费）也是橙色；用完了又没得付是红色
    var level: UsageLevel {
        let full = reached != nil || (used_percent ?? 0) >= 100
        if usage_allowed == false || (full && !paid) { return .out }
        if full { return .overflow }
        if (used_percent ?? 0) >= 90 { return .low }
        return .normal
    }

    var tint: Color {
        switch level {
        case .normal: return .accentColor
        case .low, .overflow: return .orange
        case .out: return .red
        }
    }

    /// 圈画多满：用完了就是满圈
    var fraction: Double { level == .overflow || level == .out ? 1 : min(max(used_percent ?? 0, 0), 100) / 100 }

    /// 显示的整数：用了一点就至少写 1%，没满不写 100%
    var shownPercent: Int {
        guard let p = used_percent, p > 0 else { return 0 }
        if p >= 100 { return 100 }
        return min(max(Int(p.rounded()), 1), 99)
    }

    private var windowText: String {
        switch window_minutes ?? 0 {
        case 10080: return "本周"
        case 1440: return "今天"
        case 300: return "5 小时内"
        case 40000...46000: return "本月"
        default: return "本周期"
        }
    }

    var usedText: String? { used_percent == nil ? nil : "\(windowText)已用 \(shownPercent)%" }

    var resetText: String? {
        guard let t = resets_at else { return nil }
        let d = Date(timeIntervalSince1970: t)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        let time = f.string(from: d)
        var cal = Calendar.current
        cal.firstWeekday = 2  // 周一算一周的开始，“下周三”才说得通
        if cal.isDateInToday(d) { return "今天 \(time) 重置" }
        if cal.isDateInTomorrow(d) { return "明天 \(time) 重置" }
        f.dateFormat = "EEE"
        if cal.isDate(d, equalTo: Date(), toGranularity: .weekOfYear) { return "\(f.string(from: d)) \(time) 重置" }
        if let next = cal.date(byAdding: .weekOfYear, value: 1, to: Date()),
           cal.isDate(d, equalTo: next, toGranularity: .weekOfYear) {
            return "下\(f.string(from: d)) \(time) 重置"
        }
        f.dateFormat = "M月d日"
        return "\(f.string(from: d)) \(time) 重置"
    }

    var creditsText: String? {
        if unlimited == true { return "\(info.balanceLabel)不限" }
        guard has_credits == true else { return nil }
        guard let b = credits_balance, let v = Double(b) else { return info.payLater }
        if info.dollars { return "\(info.balanceLabel) $" + String(format: "%.2f", v) }
        let n = NumberFormatter()
        n.numberStyle = .decimal
        n.maximumFractionDigits = 0
        return "\(info.balanceLabel) \(n.string(from: NSNumber(value: v)) ?? b)"
    }

    /// 第一行：“本周已用 95%”“本周额度用完了，正在用积分”
    var headline: String {
        switch level {
        case .normal, .low: return usedText ?? ""
        case .overflow: return "\(windowText)额度用完了，\(info.paying)"
        case .out: return "\(windowText)额度用完了"
        }
    }

    /// 设置里的第二行
    var detailLine: String {
        if level == .out {
            let reset = resetText ?? "重置"
            return info.id == "codex" ? "\(reset)前用不了 Codex 整理" : reset
        }
        return [resetText, creditsText].compactMap { $0 }.joined(separator: " · ")
    }

    /// 面板里圈旁边的一小行
    var shortLine: String { level == .overflow ? info.paying : (resetText ?? "") }

    /// 面板里鼠标停在圈上时的说明
    var helpText: String {
        [headline, resetText, level == .overflow ? creditsText : (paid ? info.payLater : nil)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var accessibilityText: String {
        [headline, resetText, creditsText].compactMap { $0 }.joined(separator: "，")
    }
}

// MARK: - 圈

/// 用量圈：中间写百分比；用完了在花积分是卡片图标，用完了没得付是感叹号
struct UsageRing: View {
    /// nil：还在读
    let usage: ServiceUsage?
    var size: CGFloat = 26
    var line: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle().inset(by: line / 2).stroke(.quaternary, lineWidth: line)
            if let u = usage, u.ok {
                Circle().inset(by: line / 2).trim(from: 0, to: u.fraction)
                    .stroke(u.tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                switch u.level {
                case .out:
                    Image(systemName: "exclamationmark").font(.system(size: size * 0.38, weight: .bold))
                        .foregroundStyle(.red)
                case .overflow:
                    Image(systemName: "creditcard.fill").font(.system(size: size * 0.3))
                        .foregroundStyle(.orange)
                default:
                    Text("\(u.shownPercent)")
                        .font(.system(size: size * 0.34, weight: .semibold, design: .rounded)).monospacedDigit()
                }
            } else if usage == nil {
                ProgressView().controlSize(.mini)
            } else {
                Text("–").font(.system(size: size * 0.4, weight: .medium)).foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 面板

/// 面板顶部一排用量圈（像系统的“电池”小组件），每行两个
struct UsageStrip: View {
    @ObservedObject var model: AppModel
    @AppStorage(UsageService.hiddenKey) private var hidden = ""

    var body: some View {
        let items = model.panelUsage(hidden: UsageService.hidden(hidden))
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8, alignment: .leading),
                                    GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(items, id: \.info.id) { UsageItem(usage: $0) }
                }
                if let warning = model.engineBlockedText {
                    Text(warning).font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8).padding(.top, 5).padding(.bottom, 3)
        }
    }
}

struct UsageItem: View {
    let usage: ServiceUsage

    var body: some View {
        HStack(spacing: 8) {
            UsageRing(usage: usage)
            VStack(alignment: .leading, spacing: 1) {
                Text(usage.info.name).font(.system(size: 13))
                Text(usage.shortLine).font(.system(size: 11)).lineLimit(1)
                    .foregroundStyle(usage.level == .out ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            }
        }
        .help(usage.helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(usage.info.name) 用量")
        .accessibilityValue(usage.accessibilityText)
    }
}

// MARK: - 设置

/// 设置 › 服务 › 用量 里的一行：圈、用量、重置时间，右边开关决定面板里显示不显示
struct UsageSettingsRow: View {
    let service: UsageService
    let usage: ServiceUsage?
    @Binding var shown: Bool

    var body: some View {
        Toggle(isOn: $shown) {
            HStack(spacing: 10) {
                UsageRing(usage: usage, size: 32, line: 3.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(usage?.ok == true && usage?.level == .out ? AnyShapeStyle(Color.red)
                                                                                : AnyShapeStyle(.primary))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityLabel("在面板里显示\(service.name)用量。\(title)，\(detail)")
    }

    private var title: String {
        guard let u = usage, u.ok else { return service.name }
        return "\(service.name) · \(u.headline)"
    }

    private var detail: String {
        guard let u = usage else { return "读取中…" }
        guard u.ok else { return u.error ?? "读不到用量" }
        return u.detailLine
    }
}

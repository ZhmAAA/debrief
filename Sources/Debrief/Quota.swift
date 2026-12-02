import Foundation

/// codex-quota 子命令的结果：Codex 账号的额度
struct CodexQuota: Codable {
    let ok: Bool
    let used_percent: Double?
    let window_minutes: Int?
    let resets_at: Double?
    let has_credits: Bool?
    let unlimited: Bool?
    let credits_balance: String?
    let plan: String?
    let reached: String?
    let usage_allowed: Bool?
    let error: String?

    var usedText: String? {
        guard let p = used_percent else { return nil }
        let window: String
        switch window_minutes {
        case 10080: window = "本周"
        case 1440: window = "今天"
        case 300: window = "5 小时内"
        default: window = "本周期"
        }
        return "\(window)已用 \(Int(p.rounded()))%"
    }

    var resetText: String? {
        guard let t = resets_at else { return nil }
        let d = Date(timeIntervalSince1970: t)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天 \(f.string(from: d)) 重置" }
        if cal.isDateInTomorrow(d) { return "明天 \(f.string(from: d)) 重置" }
        f.dateFormat = "M月d日 HH:mm"
        return "\(f.string(from: d)) 重置"
    }

    var creditsText: String? {
        if unlimited == true { return "积分不限" }
        guard has_credits == true, let b = credits_balance, let v = Double(b) else { return nil }
        let n = NumberFormatter()
        n.numberStyle = .decimal
        n.maximumFractionDigits = 0
        return "积分余额 \(n.string(from: NSNumber(value: v)) ?? b)"
    }

    /// 设置里一行显示
    var summary: String {
        [usedText, resetText, creditsText].compactMap { $0 }.joined(separator: " · ")
    }

    /// 额度用完、没有积分兜底：现在用 Codex 整理会失败
    var exhausted: Bool { usage_allowed == false || (reached != nil && has_credits != true) }
    /// 快用完了：面板里提醒一下
    var isLow: Bool { exhausted || reached != nil || (used_percent ?? 0) >= 90 }
}

/// 额度快用完时，面板里的提醒条
import SwiftUI

struct QuotaBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let q = model.codexQuota {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 12))
                        .foregroundStyle(q.exhausted ? Color.orange : Color.secondary)
                    Text("Codex " + ([q.usedText, q.resetText].compactMap { $0 }.joined(separator: "，")))
                        .font(.system(size: 12, weight: .medium))
                }
                Text(detail(q)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((q.exhausted ? Color.orange : Color.primary).opacity(q.exhausted ? 0.12 : 0.05),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
        }
    }

    private func detail(_ q: CodexQuota) -> String {
        if q.exhausted { return "额度已用完，重置前用 Codex 整理会失败；可以把“整理”换成本地模型，或等重置后再处理。" }
        if q.unlimited == true { return "超出后会用积分继续。" }
        if let c = q.creditsText { return "超出后会从积分里扣（\(c)）。" }
        return "长录音可以先把推理强度调成“中”，省一些额度。"
    }
}

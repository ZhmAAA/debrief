import AppKit
import SwiftUI

// MARK: - 颜色

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32, alpha: CGFloat = 1) { self.init(nsColor: NSColor(hex: hex, alpha: alpha)) }

    /// 随浅色/深色外观变化的颜色
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: NSColor(name: nil) { ap in
            ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

enum Theme {
    static let brandTop = Color(hex: 0x8A96FF)
    static let brandBottom = Color(hex: 0x4B3FE6)
    static let gradient = LinearGradient(colors: [brandTop, brandBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)

    static let accent = Color(light: 0x574CE8, dark: 0x9BA2FF)
    static let accentSoft = Color(light: 0x574CE8, dark: 0x9BA2FF, lightAlpha: 0.09, darkAlpha: 0.16)
    static let panel = Color(light: 0xF2F2F6, dark: 0x1C1C1F)
    static let card = Color(light: 0xFFFFFF, dark: 0x2A2A2E)
    static let hairline = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.07, darkAlpha: 0.09)
    static let hover = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.04, darkAlpha: 0.06)
    static let success = Color(light: 0x28B463, dark: 0x3DD68C)
    static let danger = Color(light: 0xE5484D, dark: 0xFF6369)
    static let shadow = Color(light: 0x000000, dark: 0x000000, lightAlpha: 0.05, darkAlpha: 0)
}

// MARK: - 通用外观

struct Card: ViewModifier {
    var radius: CGFloat = 14
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5))
            .shadow(color: Theme.shadow, radius: 2, y: 1)
    }
}

extension View {
    func card(radius: CGFloat = 14) -> some View { modifier(Card(radius: radius)) }
}

/// 主按钮：品牌渐变
struct PrimaryButtonStyle: ButtonStyle {
    var enabled = true
    var height: CGFloat = 40
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: height < 40 ? 12.5 : 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.gradient))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
            .shadow(color: Theme.brandBottom.opacity(enabled ? 0.3 : 0), radius: 8, y: 3)
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.38)
            .contentShape(Rectangle())
    }
}

/// 次按钮：卡片底
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
    }
}

/// 小胶囊按钮：品牌色文字
struct PillButtonStyle: ButtonStyle {
    var filled = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(filled ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.accent))
            .padding(.horizontal, 11)
            .padding(.vertical, 4.5)
            .background(Capsule().fill(filled ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.accentSoft)))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// 图标按钮：悬停时出现圆底
struct IconButtonLabel: View {
    let systemName: String
    @StateObject private var hover = Flag()
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .background(Circle().fill(hover.on ? Theme.hover : .clear))
            .contentShape(Circle())
            .onHover { hover.on = $0 }
    }
}

// 当前 SDK 的 @State 是宏，命令行工具里没有对应插件，用 @StateObject 代替。
final class Flag: ObservableObject {
    @Published var on = false
}

// MARK: - Logo

/// 标志图形：三根声波竖条，接三行文字——「声音变成文档」。设计稿尺寸 492×350。
struct LogoGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width / 492, rect.height / 350)
        let ox = rect.midX - 246 * s, oy = rect.midY - 175 * s
        var p = Path()
        func pill(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            p.addRoundedRect(in: CGRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s),
                             cornerSize: CGSize(width: 30 * s, height: 30 * s))
        }
        let bars: [(CGFloat, CGFloat)] = [(30, 170), (128, 350), (226, 240)]
        for (cx, h) in bars { pill(cx - 30, 175 - h / 2, 60, h) }
        let lines: [(CGFloat, CGFloat)] = [(71, 462), (175, 462), (279, 390)]
        for (cy, end) in lines { pill(294, cy - 30, end - 294 + 30, 60) }
        return p
    }
}

/// 界面里用的小号 App 图标
struct LogoBadge: View {
    var size: CGFloat = 32
    var active = true
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.secondary.opacity(0.35)))
            .frame(width: size, height: size)
            .overlay(LogoGlyph().fill(.white).padding(size * 0.2))
            .shadow(color: Theme.brandBottom.opacity(active ? 0.25 : 0), radius: 4, y: 2)
    }
}

enum MenuBarIcon {
    /// 菜单栏图标（模板图，跟随系统明暗）：未连接时变淡，处理中右下角加一个点。
    static func image(dimmed: Bool, busy: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 21, height: 16), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(NSColor.black.withAlphaComponent(dimmed ? 0.45 : 1).cgColor)
            ctx.addPath(LogoGlyph().path(in: CGRect(x: 1, y: 1.5, width: 18.5, height: 13)).cgPath)
            ctx.fillPath()
            if busy {
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: CGRect(x: 13.5, y: 9, width: 8, height: 8))
                ctx.setBlendMode(.normal)
                ctx.fillEllipse(in: CGRect(x: 15, y: 10.5, width: 5, height: 5))
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

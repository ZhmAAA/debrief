import AppKit
import SwiftUI

// 当前 SDK 的 @State 是宏，命令行工具里没有对应插件，用 @StateObject 代替。
final class Flag: ObservableObject {
    @Published var on = false
}

// MARK: - Logo

/// 标志图形：三根声波竖条，接三行文字——「声音变成文档」。方头，不做圆角。设计稿 20×14。
struct LogoGlyph: Shape {
    /// 0...1 的竖条高度（左到中），nil 用静态高度
    var bars: [CGFloat]? = nil

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width / 20, rect.height / 14)
        let ox = rect.midX - 10 * s, oy = rect.midY - 7 * s
        let w: CGFloat = 2.2
        var p = Path()
        func box(_ x: CGFloat, _ y: CGFloat, _ bw: CGFloat, _ bh: CGFloat) {
            p.addRect(CGRect(x: ox + x * s, y: oy + y * s, width: bw * s, height: bh * s))
        }
        // 竖条：中心 x、上下端点（square cap 即上下各多出半个线宽）
        let staticBars: [(CGFloat, CGFloat, CGFloat)] = [(2, 4.6, 9.4), (6, 1.6, 12.4), (10, 3.2, 10.8)]
        for (i, (cx, y1, y2)) in staticBars.enumerated() {
            var top = y1, bottom = y2
            if let bars, i < bars.count {
                let h = 3 + (10.8 - 3) * bars[i]
                top = 7 - h / 2; bottom = 7 + h / 2
            }
            box(cx - w / 2, top - w / 2, w, bottom - top + w)
        }
        // 三行文字
        let lines: [(CGFloat, CGFloat)] = [(3, 18.6), (7, 18.6), (11, 16.4)]
        for (cy, end) in lines { box(14 - w / 2, cy - w / 2, end - 14 + w, w) }
        return p
    }
}

enum MenuBarIcon {
    /// 处理中竖条高度的几帧（左、中、右）
    private static let frames: [[CGFloat]] = [
        [0.70, 0.35, 1.00], [0.45, 0.70, 0.80], [0.25, 1.00, 0.55], [0.45, 0.80, 0.35],
        [0.70, 0.55, 0.55], [0.90, 0.35, 0.80],
    ]

    /// 菜单栏图标（模板图，跟随系统明暗）：未连接时变淡，处理中竖条跳动。
    static func image(dimmed: Bool, busyFrame: Int?) -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 15), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(NSColor.black.withAlphaComponent(dimmed ? 0.45 : 1).cgColor)
            let bars = busyFrame.map { frames[$0 % frames.count] }
            ctx.addPath(LogoGlyph(bars: bars).path(in: rect.insetBy(dx: 0.5, dy: 0.5)).cgPath)
            ctx.fillPath()
            return true
        }
        img.isTemplate = true
        return img
    }
}

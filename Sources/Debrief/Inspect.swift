import AppKit
import SwiftUI

/// 面板背景：和系统 Wi‑Fi、电池菜单一样的 Liquid Glass。
/// MenuBarExtra 自带的窗口背景是不透明的灰色，这里把窗口设成透明、藏掉它自带的背景，
/// 再在内容后面放系统的玻璃视图（macOS 26 起是 NSGlassEffectView，更早用菜单材质）。
struct PanelGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> GlassHostView { GlassHostView() }
    func updateNSView(_ nsView: GlassHostView, context: Context) {}
}

final class GlassHostView: NSView {
    static let cornerRadius: CGFloat = 16
    private var configuredWindow: NSWindow?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let v: NSView
        if #available(macOS 26, *) {
            let g = NSGlassEffectView()
            g.cornerRadius = Self.cornerRadius
            v = g
        } else {
            let e = NSVisualEffectView()
            e.material = .menu
            e.blendingMode = .behindWindow
            e.state = .active
            e.wantsLayer = true
            e.layer?.cornerRadius = Self.cornerRadius
            e.layer?.masksToBounds = true
            v = e
        }
        v.frame = bounds
        v.autoresizingMask = [.width, .height]
        addSubview(v)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let w = window, w !== configuredWindow else { return }
        configuredWindow = w
        // 下一轮再改，等 SwiftUI 把窗口内部的视图都搭好
        DispatchQueue.main.async { [weak self] in self?.configure(w) }
    }

    private func configure(_ w: NSWindow) {
        w.isOpaque = false
        w.backgroundColor = .clear
        // 不用系统阴影：菜单栏面板的窗口阴影会在整个矩形范围内挖空，
        // 圆角外面那一小块没有阴影，看上去是一个白色的方块（截图实测，重算阴影也没用）。
        // 面板靠玻璃本身的描边和背景区分开，和控制中心的面板一样。
        w.hasShadow = false
        if let root = w.contentView?.superview ?? w.contentView {
            hideSystemBackgrounds(in: root)
            root.wantsLayer = true
            root.layer?.cornerRadius = Self.cornerRadius
            root.layer?.cornerCurve = .continuous
            root.layer?.masksToBounds = true
        }
        if !AppModel.isHeadless { PanelInspector.log(w) }
    }

    /// 藏掉窗口自带的材质视图（不包括我们自己的玻璃）
    private func hideSystemBackgrounds(in view: NSView) {
        for sub in view.subviews {
            if sub === self || sub.isDescendant(of: self) { continue }
            if sub is NSVisualEffectView { sub.isHidden = true; continue }
            if #available(macOS 26, *), sub is NSGlassEffectView { sub.isHidden = true; continue }
            hideSystemBackgrounds(in: sub)
        }
    }
}

/// 第一次打开面板时，把窗口的视图层级写到 ~/Debrief/cache/panel-window.txt，方便排查背景问题。
@MainActor
enum PanelInspector {
    private static var logged = false

    static func log(_ w: NSWindow) {
        guard !logged else { return }
        logged = true
        var out = "WINDOW \(type(of: w)) frame=\(w.frame) opaque=\(w.isOpaque) bg=\(String(describing: w.backgroundColor))\n"
        if let root = w.contentView?.superview ?? w.contentView { dump(root, depth: 1, into: &out) }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Debrief/cache/panel-window.txt")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? out.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func dump(_ v: NSView, depth: Int, into out: inout String) {
        guard depth < 16 else { return }
        var line = String(repeating: "  ", count: depth) + "\(type(of: v)) \(v.frame.size)"
        if let e = v as? NSVisualEffectView {
            line += " material=\(e.material.rawValue) blending=\(e.blendingMode.rawValue) state=\(e.state.rawValue)"
        }
        if v.isHidden { line += " HIDDEN" }
        if v.wantsLayer, let c = v.layer?.backgroundColor { line += " layerBG=\(c)" }
        out += line + "\n"
        for s in v.subviews { dump(s, depth: depth + 1, into: &out) }
    }
}

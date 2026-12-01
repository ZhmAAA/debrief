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

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let w = window, w !== configuredWindow else { return }
        configuredWindow = w
        // 下一轮再改，等 SwiftUI 把窗口内部的视图都搭好
        DispatchQueue.main.async { [weak self] in self?.configure(w) }
    }

    /// 面板高度会随内容变（插拔设备、切换处理状态），每次都要重算阴影
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshShadow()
    }

    private func configure(_ w: NSWindow) {
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        if let root = w.contentView?.superview ?? w.contentView {
            hideSystemBackgrounds(in: root)
            root.wantsLayer = true
            root.layer?.cornerRadius = Self.cornerRadius
            root.layer?.cornerCurve = .continuous
            root.layer?.masksToBounds = true
        }
        // 窗口每次弹出、改变大小时重算阴影
        let nc = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshShadow() }
            })
        }
        refreshShadow()
        if !AppModel.isHeadless { PanelInspector.log(w) }
    }

    /// 系统按窗口里“画出来的形状”算阴影。玻璃和圆角裁剪是异步画的，
    /// 早算会得到方形阴影，圆角外面就露出一块方的底色。所以等画完再算，并且稍后再补算一次。
    private func refreshShadow() {
        guard let w = window else { return }
        DispatchQueue.main.async {
            w.displayIfNeeded()
            w.invalidateShadow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            w.displayIfNeeded()
            w.invalidateShadow()
        }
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

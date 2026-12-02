import AppKit
import SwiftUI

/// 让菜单栏面板始终“刚好包住内容、顶边贴着菜单栏”。
///
/// 面板高度会在打开时变化（关掉开机启动提示、切到处理进度页、依赖提示出现或消失）。
/// 菜单栏弹窗跟着变时有两种走样，背景又是透明玻璃，都会在菜单栏下面露出一截空白：
/// - 窗口缩小时固定的是底边，顶边往下掉；
/// - 窗口没跟着内容一起变矮，多出来的那截没有内容、也没有玻璃。
/// 这里挂在面板内容的背景上：内容大小一变、窗口大小一变、面板重新弹出，
/// 就把窗口调成和内容一样高，并把顶边放回菜单栏下方。
struct PanelTopPin: NSViewRepresentable {
    /// 面板每次弹出时调一次（这个视图只在菜单栏面板里，设置窗口变成前台不会触发）
    var onShow: @MainActor () -> Void = {}

    func makeNSView(context: Context) -> PinView {
        let v = PinView()
        v.onShow = onShow
        return v
    }
    func updateNSView(_ nsView: PinView, context: Context) { nsView.onShow = onShow }

    final class PinView: NSView {
        var onShow: @MainActor () -> Void = {}
        private var observers: [NSObjectProtocol] = []
        /// 面板刚弹出时系统摆好的顶边位置（找不到菜单栏图标所在的窗口时用它）
        private var shownTop: CGFloat?
        private var pinning = false

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let w = window else { return }
            let nc = NotificationCenter.default
            // 系统可能在我们调整之后，又按旧的底边把窗口挪回去（大小不变只是移动），所以移动也要管
            for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
                observers.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.schedulePin() }
                })
            }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
                observers.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.windowShown() }
                })
            }
            windowShown()
        }

        /// 面板内容变高变矮时，这个背景视图跟着变
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            schedulePin()
        }

        private func windowShown() {
            guard let w = window else { return }
            if w.occlusionState.contains(.visible) {
                if shownTop == nil {  // 刚弹出（收起后再打开）
                    shownTop = w.frame.maxY
                    onShow()
                }
                schedulePin()
            } else {
                shownTop = nil  // 面板收起：下次弹出时重新记
            }
        }

        /// 等这一轮布局做完再调整，避免和系统自己的缩放打架
        private func schedulePin() {
            DispatchQueue.main.async { [weak self] in self?.pin() }
        }

        /// 顶边应该在的位置：菜单栏图标所在窗口的下沿再往下 2pt（和系统第一次弹出时一样）
        private var desiredTop: CGFloat? {
            guard let w = window else { return nil }
            let statusWindow = NSApp.windows.first {
                $0 !== w && String(describing: type(of: $0)).contains("StatusBarWindow")
                    && $0.screen == w.screen && $0.frame.intersects(NSRect(x: w.frame.minX - 400, y: $0.frame.minY,
                                                                          width: w.frame.width + 800, height: $0.frame.height))
            }
            if let s = statusWindow { return s.frame.minY - 2 }
            return shownTop
        }

        private func pin() {
            if ProcessInfo.processInfo.environment["DEBRIEF_NO_PIN"] != nil { return }  // 调试对照用：关掉这个修复
            guard !pinning, let w = window, w.occlusionState.contains(.visible), let top = desiredTop else { return }
            // 内容实际有多高（这个视图是面板内容的背景，和内容一样大）
            let contentHeight = bounds.height
            guard contentHeight > 40 else { return }
            let chrome = w.frame.height - (w.contentView?.frame.height ?? w.frame.height)  // 无边框窗口一般是 0
            let height = contentHeight + chrome
            let target = NSRect(x: w.frame.minX, y: top - height, width: w.frame.width, height: height)
            guard abs(w.frame.maxY - target.maxY) > 0.5 || abs(w.frame.height - target.height) > 0.5 else { return }
            pinning = true
            w.setFrame(target, display: true)
            pinning = false
        }
    }
}

import AppKit
import SwiftUI

/// 提示词编辑框：按 Markdown 写，边写边显示格式——## 变成小标题，**加粗** 变粗体，- 变列表，
/// 表格的竖线和标记符号变淡。原文始终是 Markdown，存下来的就是写进去的文字。
struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.textContainerInset = NSSize(width: 2, height: 6)
        tv.font = MarkdownStyler.body
        tv.string = text
        MarkdownStyler.apply(to: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let tv = scroll.documentView as! NSTextView
        // 正在用拼音等输入法打字（还没选字）时不能动文字，否则会把候选打断
        if tv.string != text && !tv.hasMarkedText() {
            tv.string = text
            MarkdownStyler.apply(to: tv)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        init(_ p: MarkdownEditor) { parent = p }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            parent.text = tv.string
            // 输入法还在组字时先不排版，选完字（文字真正落下）再排
            if !tv.hasMarkedText() { MarkdownStyler.apply(to: tv) }
        }
    }
}

enum MarkdownStyler {
    static let body = NSFont.systemFont(ofSize: 13)

    static func apply(to tv: NSTextView) {
        guard let storage = tv.textStorage else { return }
        let text = storage.string as NSString
        let full = NSRange(location: 0, length: text.length)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.paragraphSpacing = 4
        storage.beginEditing()
        storage.setAttributes([.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: para], range: full)
        let marker: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.tertiaryLabelColor]

        text.enumerateSubstrings(in: full, options: .byLines) { line, range, _, _ in
            guard let line else { return }
            // 标题
            if let m = line.range(of: #"^#{1,6}\s"#, options: .regularExpression) {
                let level = line.distance(from: line.startIndex, to: m.upperBound) - 1
                let size: CGFloat = level == 1 ? 19 : (level == 2 ? 16 : 14)
                let hPara = NSMutableParagraphStyle()
                hPara.paragraphSpacingBefore = 6
                hPara.paragraphSpacing = 3
                storage.addAttributes([.font: NSFont.systemFont(ofSize: size, weight: .bold), .paragraphStyle: hPara], range: range)
                storage.addAttributes(marker, range: NSRange(location: range.location, length: level + 1))
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .regular),
                                     range: NSRange(location: range.location, length: level + 1))
            }
            // 列表
            if let m = line.range(of: #"^\s*([-*+]|\d+\.)\s"#, options: .regularExpression) {
                let len = line.distance(from: line.startIndex, to: m.upperBound)
                storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor,
                                     range: NSRange(location: range.location, length: len))
            }
            // 表格
            if line.hasPrefix("|") {
                let ns = line as NSString
                for i in 0..<ns.length where ns.character(at: i) == 124 { // |
                    storage.addAttributes(marker, range: NSRange(location: range.location + i, length: 1))
                }
                if line.range(of: #"^\|[\s\-:|]+\|?$"#, options: .regularExpression) != nil {
                    storage.addAttributes(marker, range: range)
                }
            }
        }
        // **加粗**
        if let re = try? NSRegularExpression(pattern: #"\*\*(.+?)\*\*"#) {
            for m in re.matches(in: storage.string, range: full) {
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .bold), range: m.range(at: 1))
                storage.addAttributes(marker, range: NSRange(location: m.range.location, length: 2))
                storage.addAttributes(marker, range: NSRange(location: m.range.location + m.range.length - 2, length: 2))
            }
        }
        // `代码`
        if let re = try? NSRegularExpression(pattern: #"`([^`]+)`"#) {
            for m in re.matches(in: storage.string, range: full) {
                storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), range: m.range)
            }
        }
        storage.endEditing()
        tv.typingAttributes = [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
    }
}

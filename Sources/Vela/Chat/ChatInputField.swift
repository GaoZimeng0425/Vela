import AppKit
import StatusSurface
import SwiftUI

/// 对话窗口的草稿(控制器持有:发送失败时把文字还回输入框)。
@MainActor
final class ChatInputModel: ObservableObject {
    @Published var draft = ""
    /// 请求输入框拿焦点(窗口打开时)
    @Published var focusToken = 0
}

/// 多行输入框(NSTextView):回车发送、⇧回车在光标处换行,最多长到 6 行后滚动。
/// 不用 SwiftUI 的 onKeyPress:它可能在输入法之前截到回车,拼音「回车上屏」会被当成发送。
/// NSTextView 的 `insertNewline:` 命令只在输入法处理完之后才到,另外再查一次正在组字的内容兜底。
struct ChatInputField: NSViewRepresentable {
    @Binding var text: String
    let focusToken: Int
    let onSubmit: () -> Void
    @Binding var height: CGFloat
    /// 「/ 与 $ 命令弹窗」:上报光标前的文字与失焦,弹窗开着时把上下键、回车、Tab、Esc 交给它(nil = 不接);没开时 Tab 移焦点
    var menu: ComposerMenuModel?
    /// 被审批卡盖着(ApprovalCover):不收键盘,文字、光标、撤销都留着;揭开后把焦点还给它(盖上之前有焦点才还)。
    /// 整张卡停用(界面预览里的样例)时也一样不收键盘、不抢焦点
    var isCovered = false

    static let font = NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize)
    static let maxLines: CGFloat = 6

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.delegate = context.coordinator
        textView.font = Self.font
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.setAccessibilityLabel("给 Vela 发消息")
        context.coordinator.textView = textView
        context.coordinator.fade = ClipViewFade(scroll) { [weak textView] in textView.flatMap(Self.typingRect) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if textView.string != text, !textView.hasMarkedText() {
            // 程序改字(发送后清空、语音接在末尾):不当成用户在打字上报给命令弹窗;弹窗开着就下一拍收起(不在视图更新中改状态)
            coordinator.isProgrammatic = true
            textView.string = text
            coordinator.isProgrammatic = false
            if let menu, menu.state.isOpen { DispatchQueue.main.async { menu.close() } }
            DispatchQueue.main.async { coordinator.recalculateHeight() } // 不在视图更新中改高度状态
        }
        let isCovered = isCovered || !context.environment.isEnabled
        if coordinator.isCovered != isCovered {
            DispatchQueue.main.async { coordinator.setCovered(isCovered) } // 不在视图更新中改焦点
        }
        if coordinator.lastFocusToken != focusToken {
            coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { coordinator.takeFocus() }
        }
        textView.needsDisplay = true
    }

    /// 正在打字的那几行(文档坐标):光标所在行,输入法组字时是组着的那一段。选中一段文字时不算在打字,返回 nil
    static func typingRect(in textView: NSTextView) -> NSRect? {
        guard let layout = textView.layoutManager else { return nil }
        let range = textView.hasMarkedText() ? textView.markedRange() : textView.selectedRange()
        guard textView.hasMarkedText() || range.length == 0 else { return nil }
        let string = textView.string as NSString
        let line: (Int) -> NSRect = { index in
            // 停在末尾换行之后的光标在那个多出来的空行上
            if index >= string.length, string.length == 0 || string.hasSuffix("\n") { return layout.extraLineFragmentRect }
            let glyph = layout.glyphIndexForCharacter(at: min(index, string.length - 1))
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        let rect = line(range.location).union(line(NSMaxRange(range)))
        return rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        weak var textView: NSTextView?
        /// 超过 6 行时上下边的渐隐
        var fade: ClipViewFade?
        var lastFocusToken = -1
        /// 正在由程序改字(updateNSView):这期间的文字、光标变化不上报给命令弹窗
        var isProgrammatic = false
        private(set) var isCovered = false
        /// 揭开后要不要把焦点还给输入框:盖上时它有焦点,或盖着时有人替它请过焦点(开窗、语音识别出字)
        private var refocusWhenUncovered = false

        init(_ parent: ChatInputField) {
            self.parent = parent
        }

        /// 盖上:交出焦点,并改成不可选中——AppKit 不给不可选中的输入框焦点(点、Tab、切回窗口都一样),键盘到不了它
        func setCovered(_ covered: Bool) {
            guard let textView, covered != isCovered else { return }
            isCovered = covered
            if covered {
                if textView.hasMarkedText() { // 输入法还在组字:照已经打出来的样子留下,别随焦点一起没了
                    textView.unmarkText()
                    textView.inputContext?.discardMarkedText()
                    parent.text = textView.string
                }
                refocusWhenUncovered = textView.window?.firstResponder === textView
                if refocusWhenUncovered { textView.window?.makeFirstResponder(nil) }
                textView.isSelectable = false // 连同不可编辑
            } else {
                textView.isEditable = true // 连同可选中
                if refocusWhenUncovered { takeFocus() }
                refocusWhenUncovered = false
            }
        }

        /// 焦点给输入框;被盖着时先记下,揭开再给
        func takeFocus() {
            guard let textView else { return }
            if isCovered { refocusWhenUncovered = true } else { textView.window?.makeFirstResponder(textView) }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            recalculateHeight()
            fade?.refresh()
            if !isProgrammatic { parent.menu?.textChanged(in: textView) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            fade?.refresh()
            guard let textView, !isProgrammatic else { return }
            parent.menu?.textChanged(in: textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.menu?.editingEnded()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if textView.hasMarkedText() { return false } // 输入法还在组字:交给输入法
            if parent.menu?.handle(selector) == true { return true } // 命令弹窗开着:上下键、回车、Tab、Esc 归它
            if parent.menu?.state.isOpen != true, moveFocus(selector, from: textView) { return true }
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil) // ⇧回车:在光标处换行
                return true
            }
            parent.onSubmit()
            return true
        }

        /// Tab 移到后一个控件,⇧Tab 移到前一个:多行输入框默认把 Tab 打成制表符,只用键盘的人就出不去了
        private func moveFocus(_ selector: Selector, from textView: NSTextView) -> Bool {
            switch selector {
            case #selector(NSResponder.insertTab(_:)): textView.window?.selectKeyView(following: textView)
            case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectKeyView(preceding: textView)
            default: return false
            }
            return true
        }

        func recalculateHeight() {
            guard let textView, let container = textView.textContainer, let layout = textView.layoutManager else { return }
            layout.ensureLayout(for: container)
            let line = ChatInputField.font.boundingRectForFont.height
            let used = layout.usedRect(for: container).height + textView.textContainerInset.height * 2
            let height = min(max(used, line + 8), line * ChatInputField.maxLines + 8)
            if abs(parent.height - height) > 0.5 { parent.height = height }
        }
    }
}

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

/// 会说「组字走了一步」的输入框:输入法组字的每一步都不发「文字变了」,光标那条通知又来得太早(那时组着的字还没落定),
/// 所以在系统处理完输入法的消息之后再说一声
final class ComposingTextView: NSTextView {
    var onComposing: (() -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onComposing?()
    }

    override func unmarkText() {
        super.unmarkText()
        onComposing?()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onComposing?()
    }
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
    /// 输入法正在组字(拼音还没上屏):这几个字不算草稿,却已经画在输入框里了,占位字要跟着让开
    var isComposing: Binding<Bool> = .constant(false)

    static let font = NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize)
    static let maxLines: CGFloat = 6

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ComposingTextView.scrollableTextView()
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
        // 量高度要用 layoutManager,第一次取它时系统会把输入框换成旧的排版引擎(TextKit 1),正在组的字跟着丢:趁空着先换好
        _ = textView.layoutManager
        context.coordinator.textView = textView
        (textView as? ComposingTextView)?.onComposing = { [weak coordinator = context.coordinator] in coordinator?.syncComposing() }
        context.coordinator.fade = ClipViewFade(scroll) { [weak textView] in textView.flatMap(Self.typingRect) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if coordinator.composedQuietly(over: text) {
            DispatchQueue.main.async { coordinator.syncComposing() } // 不在视图更新中改草稿
        } else if textView.string != text, !textView.hasMarkedText() {
            // 程序改字(发送后清空、语音接在末尾):不当成用户在打字上报给命令弹窗;弹窗开着就下一拍收起(不在视图更新中改状态)
            coordinator.isProgrammatic = true
            textView.string = text
            coordinator.isProgrammatic = false
            coordinator.dropComposing()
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
        /// 开始组字时的草稿;没在组字是空的
        private var draftBeforeComposing: String?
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
                    textView.unmarkText() // 收进草稿由 takeTyped 管:组字中刚发出去的话不能又塞回来
                    textView.inputContext?.discardMarkedText()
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
            takeTyped(textView.string)
            recalculateHeight()
            fade?.refresh()
            if !isProgrammatic { parent.menu?.textChanged(in: textView) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            fade?.refresh()
            guard let textView, !isProgrammatic else { return }
            parent.menu?.textChanged(in: textView)
        }

        /// 组着字时上报、把高度算上;组完了而字留了下来(切走焦点那一类,不发「文字变了」)就收进草稿,
        /// 不然下一次刷新会照空草稿把它擦掉
        func syncComposing() {
            guard let textView else { return }
            let composing = textView.markedRange().length > 0
            let wasComposing = parent.isComposing.wrappedValue
            if composing != wasComposing { parent.isComposing.wrappedValue = composing }
            if composing {
                if draftBeforeComposing == nil { draftBeforeComposing = parent.text }
                recalculateHeight()
            } else if wasComposing || draftBeforeComposing != nil {
                takeTyped(textView.string)
                // 没收(草稿被别处改过)就先记着:这一下收尾系统还可能再发一遍「文字变了」,等框里换成新草稿才算完(dropComposing)
                if parent.text == textView.string { draftBeforeComposing = nil }
                recalculateHeight()
            }
        }

        /// 框里的字收进草稿。组字中草稿被别处改过(发送后清空、语音接了字)就不收:以改过的为准,下一次刷新把框里换掉;
        /// 拿框里的整段盖回去的话,发出去的字又回来了
        private func takeTyped(_ typed: String) {
            if let draftBeforeComposing, parent.text != draftBeforeComposing { return }
            if draftBeforeComposing != nil { draftBeforeComposing = typed }
            if parent.text != typed { parent.text = typed }
        }

        /// 程序改了字、框里已经换掉:悄悄结束的那次组字到此为止,别等草稿碰巧变回原样时又当成没收的字
        func dropComposing() {
            guard draftBeforeComposing != nil || parent.isComposing.wrappedValue else { return }
            draftBeforeComposing = nil
            DispatchQueue.main.async { [weak self] in self?.syncComposing() } // 不在视图更新中改状态
        }

        /// 组字悄悄结束了(系统没有说一声)、字还在框里、草稿也没被别处改过:这些字是用户打的,要收进草稿,不能照旧草稿擦掉
        func composedQuietly(over text: String) -> Bool {
            guard let textView, let draftBeforeComposing, !textView.hasMarkedText() else { return false }
            return text == draftBeforeComposing && textView.string != text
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

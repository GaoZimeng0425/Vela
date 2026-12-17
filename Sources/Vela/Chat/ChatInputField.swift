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
    /// 「/ 与 $ 命令弹窗」:上报光标前的文字与失焦,弹窗开着时把上下键、回车、Tab、Esc 交给它(nil = 不接)
    var menu: ComposerMenuModel? = nil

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
            DispatchQueue.main.async { coordinator.recalculateHeight() }  // 不在视图更新中改高度状态
        }
        if coordinator.lastFocusToken != focusToken {
            coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
        textView.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        weak var textView: NSTextView?
        var lastFocusToken = -1
        /// 正在由程序改字(updateNSView):这期间的文字、光标变化不上报给命令弹窗
        var isProgrammatic = false

        init(_ parent: ChatInputField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            recalculateHeight()
            if !isProgrammatic { parent.menu?.textChanged(in: textView) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, !isProgrammatic else { return }
            parent.menu?.textChanged(in: textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.menu?.editingEnded()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }  // 输入法还在组字:交给输入法
            if parent.menu?.handle(selector) == true { return true }  // 命令弹窗开着:上下键、回车、Tab、Esc 归它
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)  // ⇧回车:在光标处换行
                return true
            }
            parent.onSubmit()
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

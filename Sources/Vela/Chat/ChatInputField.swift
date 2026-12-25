import AppKit
import StatusSurface
import SwiftUI

/// 对话窗口的草稿(控制器持有)。
@MainActor
final class ChatInputModel: ObservableObject {
    @Published var draft = ""
    /// 请求输入框拿焦点(窗口打开时)
    @Published var focusToken = 0

    /// 草稿里的附件;添加只走 `add`(ComposerAttachments)
    @Published var attachments: [ComposerAttachment] = []
    /// 还有几批附件没落定(在存盘、在等对方交文件):这期间不让发,免得话走了附件没跟上
    @Published var pendingIntakes = 0 {
        didSet { pendingChanged(from: oldValue) }
    }

    /// 附件排里出「正在接收」的占位块
    @Published var showsReceiving = false
    var receivingDelay: Duration = .milliseconds(300)
    var receivingDelayTask: Task<Void, Never>?
    /// 点掉「正在接收」就换一代:上一代还没落定的都作废
    var intakeGeneration = 0
    var promiseBatches: [PromiseBatch] = []
    /// 正拖着能收的东西悬在窗口上
    @Published private(set) var isDropTargeted = false
    var intakeTail: Task<Void, Never>?
    let store: AttachmentStore
    /// 附件收不下时说一句(窗口控制器接到消息列表的提示行)
    var notice: (String) -> Void = { _ in }
    /// 现在收不收附件(审批卡盖着时不收)
    var canAccept: () -> Bool = { true }
    /// 打开选文件的面板(窗口控制器接)
    var pickFiles: () -> Void = {}

    init(store: AttachmentStore = .standard) {
        self.store = store
    }

    func setDropTargeted(_ targeted: Bool) {
        if isDropTargeted != targeted { isDropTargeted = targeted } // 拖动中每挪一下都报,没变不惊动视图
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
    /// 附件进哪份草稿;nil = 拖放与粘贴按普通文字框处理
    var attachmentInput: ChatInputModel?

    static let font = NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize)
    static let maxLines: CGFloat = 6

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ComposerTextView.scrollableTextView()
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
        (textView as? ComposerTextView)?.input = attachmentInput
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

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        weak var textView: NSTextView?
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

import AppKit

/// 对话输入框的文字视图:拖进来的文件、粘贴的文件与图片变成附件,不插成一行路径;文字照旧。
/// 没接草稿(`input` 为 nil)时与普通的 NSTextView 一样
final class ComposerTextView: ComposingTextView {
    weak var input: ChatInputModel?
    /// 粘贴从哪儿读(测试换成自建的,不动用户的通用剪贴板)
    var pasteSource: () -> NSPasteboard = { .general }
    /// 眼下这一趟拖放归不归附件管
    private var isDraggingAttachment = false

    /// 剪贴板里是附件就收下;不是返回 false
    func attach(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, let input, input.canAccept() else { return false }
        let sources = AttachmentPasteboard.sources(on: pasteboard, for: .paste)
        input.add(sources)
        return !sources.isEmpty
    }

    override func paste(_ sender: Any?) {
        if !attach(from: pasteSource()) { super.paste(sender) }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if !attach(from: pasteSource()) { super.pasteAsPlainText(sender) }
    }

    /// 剪贴板里只有图片时,纯文本框默认把「粘贴」置灰,⌘V 也就到不了上面
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        let pastes = item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:))
        if pastes, isEditable, input != nil, AttachmentPasteboard.offers(pasteSource(), for: .paste) { return true }
        return super.validateUserInterfaceItem(item)
    }

    private func attachmentOperation(_ sender: any NSDraggingInfo) -> NSDragOperation? {
        guard let input else { return nil }
        let operation = AttachmentDrop(input: input).operation(for: sender)
        isDraggingAttachment = operation != nil
        return operation
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        attachmentOperation(sender) ?? super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        attachmentOperation(sender) ?? super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        input?.setDropTargeted(false)
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        input?.setDropTargeted(false)
        isDraggingAttachment = false
        super.draggingEnded(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isDraggingAttachment || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if isDraggingAttachment, let input { return AttachmentDrop(input: input).perform(sender) }
        return super.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        if !isDraggingAttachment { super.concludeDragOperation(sender) }
    }
}

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 剪贴板与拖放板里哪些能当附件收
@MainActor
enum AttachmentPasteboard {
    enum Purpose { case paste, drop }

    /// 按这个次序挑一种图片数据:原格式优先,TIFF 垫底(存之前转 PNG)
    private static let imageTypes: [UTType] = [.png, .jpeg, .gif, .heic, .webP, .tiff]

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map { ($0 as NSURL).filePathURL ?? $0 }
    }

    static func promises(on pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
    }

    /// 只问类型,不读数据:拖动途中每挪一下都要问
    static func offers(_ pasteboard: NSPasteboard, for purpose: Purpose) -> Bool {
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        if purpose == .drop, !filePromises(on: pasteboard).isEmpty { return true }
        return offersImage(pasteboard)
    }

    /// 要当附件收的承诺。同时给了文字、承诺的只是网址或文字剪贴的(Safari 拖链接给的 webloc)不算:那是在拖文字
    static func filePromises(on pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        let all = promises(on: pasteboard)
        guard pasteboard.string(forType: .string) != nil else { return all }
        return all.filter { receiver in receiver.contentTypes.isEmpty || !receiver.contentTypes.allSatisfy(isClipping) }
    }

    private static func isClipping(_ identifier: String) -> Bool {
        let texts: [UTType] = [.plainText, .utf8PlainText, .utf16PlainText, .rtf, .html]
        if identifier.hasSuffix("text-clipping") || identifier.hasSuffix("textclipping") { return true }
        guard let type = UTType(identifier) else { return false }
        return texts.contains(type) || type.conforms(to: .internetLocation) || type.conforms(to: .url)
    }

    /// 带文字的按文字收(Excel 复制单元格同时给文字和图);文字只是一个网址的按图收——浏览器里拷图、拖图就是这样
    private static func offersImage(_ pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.availableType(from: imageTypes.map(pasteboardType)) != nil else { return false }
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return true }
        return !text.contains(where: \.isWhitespace) && ["http", "https", "data"].contains(URL(string: text)?.scheme)
    }

    /// 现成可读的:文件,没有文件才看图片数据
    static func sources(on pasteboard: NSPasteboard, for purpose: Purpose) -> [AttachmentSource] {
        let files = files(on: pasteboard)
        if !files.isEmpty { return files.map { .file($0) } }
        guard offersImage(pasteboard) else { return [] }
        let name = purpose == .paste ? "粘贴的图片" : "拖入的图片"
        return (pasteboard.pasteboardItems ?? []).compactMap { item in
            for type in imageTypes {
                if let data = item.data(forType: pasteboardType(type)) { return .imageData(data, type: type, name: name) }
            }
            return nil
        }
    }

    private static func pasteboardType(_ type: UTType) -> NSPasteboard.PasteboardType { .init(type.identifier) }

    /// 对话窗口要接收哪些拖放类型
    static var draggedTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + imageTypes.map(pasteboardType) + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }
    }
}

/// 拖到对话窗口上的处理:窗口内容与输入框两处接到拖放,都交给它
@MainActor
struct AttachmentDrop {
    let input: ChatInputModel

    /// nil = 这一趟拖的不归附件管(拖文字),照原样处理;空 = 归附件管但现在不收(审批卡盖着)
    func operation(for dragging: any NSDraggingInfo) -> NSDragOperation? {
        guard AttachmentPasteboard.offers(dragging.draggingPasteboard, for: .drop) else { return nil }
        let accepts = input.canAccept()
        input.setDropTargeted(accepts)
        return accepts ? .copy : []
    }

    func leave() { input.setDropTargeted(false) }

    func perform(_ dragging: any NSDraggingInfo) -> Bool {
        leave()
        guard input.canAccept() else { return false }
        let pasteboard = dragging.draggingPasteboard
        // 有现成文件就用现成的;没有才让对方现写;再没有才收图片数据
        if AttachmentPasteboard.files(on: pasteboard).isEmpty {
            let promises = AttachmentPasteboard.filePromises(on: pasteboard)
            if !promises.isEmpty {
                input.receive(promises)
                return true
            }
        }
        let sources = AttachmentPasteboard.sources(on: pasteboard, for: .drop)
        input.add(sources)
        return !sources.isEmpty
    }
}

/// 对话窗口的承载视图:拖到窗口任意处都能放
final class ChatHostingView<Content: View>: NSHostingView<Content> {
    var drop: AttachmentDrop? {
        didSet { registerForDraggedTypes(AttachmentPasteboard.draggedTypes) }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        drop?.operation(for: sender) ?? []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        drop?.operation(for: sender) ?? []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { drop?.leave() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { drop?.leave() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { drop?.perform(sender) ?? false }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {}
}

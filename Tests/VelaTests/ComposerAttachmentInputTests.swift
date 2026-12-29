import AppKit
import Session
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 剪贴板、拖放、发送:附件进草稿与跟着话发出去。剪贴板全用自建的,不动用户的通用剪贴板
@MainActor
@Suite("附件的粘贴、拖放与发送", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ComposerAttachmentInputTests {
    /// 拖放途中系统给的那个对象:只有拖放板是用到的
    private final class Dragging: NSObject, @preconcurrency NSDraggingInfo {
        nonisolated(unsafe) let draggingPasteboard: NSPasteboard
        init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    private struct Setup {
        let input: ChatInputModel
        let text: ComposerTextView
        let sandbox: AttachmentSandbox
        let board: NSPasteboard
    }

    /// 真的输入框接着一份草稿
    private func withField(_ body: @MainActor (Setup) async throws -> Void) async throws {
        _ = NSApplication.shared
        let sandbox = try AttachmentSandbox()
        let board = NSPasteboard(name: .init("vela.tests.attach.\(UUID().uuidString)"))
        defer {
            sandbox.clear()
            board.releaseGlobally()
        }
        let input = ChatInputModel(store: sandbox.store)
        let field = ChatInputField(text: .constant(""), focusToken: 0, onSubmit: {}, height: .constant(26), attachmentInput: input)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: field.frame(height: 40))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        let view = try #require(ChatWindowFixture.scrollViews(in: window).lazy.compactMap { $0.view.documentView as? ComposerTextView }.first)
        view.pasteSource = { board }
        try await body(Setup(input: input, text: view, sandbox: sandbox, board: board))
    }

    private func settle(_ input: ChatInputModel) async {
        if let task = input.intakeTail { await TestWaits.value(task, within: .seconds(20)) }
    }

    private var pasteItem: NSMenuItem { NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v") }

    @Test("粘贴:剪贴板里是文件就加附件,不插路径文字")
    func pasteFile() async throws {
        try await withField { setup in
            let file = try setup.sandbox.file("周报.txt")
            setup.board.clearContents()
            setup.board.writeObjects([file as NSURL])
            setup.text.paste(nil)
            await settle(setup.input)
            #expect(setup.input.attachments.map(\.attachment.name) == ["周报.txt"])
            #expect(setup.text.string.isEmpty)
        }
    }

    @Test("粘贴:只有图片就存图加附件,「粘贴」菜单项可用")
    func pasteImage() async throws {
        try await withField { setup in
            setup.board.clearContents()
            setup.board.setData(try AttachmentSandbox.image(), forType: .png)
            #expect(setup.text.validateUserInterfaceItem(pasteItem))
            setup.text.paste(nil)
            await settle(setup.input)
            #expect(setup.input.attachments.map(\.attachment.kind) == [.image])
        }
    }

    @Test("粘贴:有文字的照旧是文字,哪怕同时带着图")
    func pasteText() async throws {
        try await withField { setup in
            setup.board.clearContents()
            setup.board.setString("三行两列", forType: .string)
            setup.board.setData(try AttachmentSandbox.image(.tiff), forType: .tiff)
            #expect(!setup.text.attach(from: setup.board))
            #expect(setup.input.attachments.isEmpty)
        }
    }

    @Test("拖文件进输入框:变成附件,不插路径;悬停有提示,离开即撤")
    func dragFile() async throws {
        try await withField { setup in
            let file = try setup.sandbox.file("周报.txt")
            setup.board.clearContents()
            setup.board.writeObjects([file as NSURL])
            let dragging = Dragging(setup.board)
            #expect(setup.text.draggingEntered(dragging) == .copy && setup.input.isDropTargeted)
            setup.text.draggingExited(dragging)
            #expect(!setup.input.isDropTargeted)
            _ = setup.text.draggingEntered(dragging)
            #expect(setup.text.prepareForDragOperation(dragging) && setup.text.performDragOperation(dragging))
            await settle(setup.input)
            #expect(setup.input.attachments.count == 1 && setup.text.string.isEmpty && !setup.input.isDropTargeted)
        }
    }

    @Test("拖文字不归附件管;浏览器里拖图(网址加图)收;被盖着时什么都不收")
    func dragOthers() async throws {
        try await withField { setup in
            let drop = AttachmentDrop(input: setup.input)
            setup.board.clearContents()
            setup.board.setString("一段话", forType: .string)
            #expect(drop.operation(for: Dragging(setup.board)) == nil)
            setup.board.clearContents()
            setup.board.setString("https://example.com/a.png", forType: .string)
            setup.board.setData(try AttachmentSandbox.image(), forType: .png)
            #expect(drop.operation(for: Dragging(setup.board)) == .copy)
            setup.input.canAccept = { false }
            #expect(drop.operation(for: Dragging(setup.board)) == [] && !setup.input.isDropTargeted)
            #expect(!drop.perform(Dragging(setup.board)))
        }
    }

    /// 上屏留影(平时不跑,见 WindowSnapshot):带附件的输入卡片与拖放提示
    @Test("留影:带附件的输入卡片", .enabled(if: WindowSnapshot.directory != nil), arguments: [false, true])
    func shots(dark: Bool) async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let files = try [sandbox.file("示意图.png", AttachmentSandbox.image()), sandbox.file("上周的项目周报与风险清单.pdf"),
                         sandbox.file("会议纪要.txt")]
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 4)) { probe in
            probe.window.alphaValue = 1
            let input = probe.controller.input
            input.draft = "帮我看看这几个"
            await TestWaits.value(input.add(files.map { .file($0) }), within: .seconds(20))
            await probe.settles { input.attachments.first?.thumbnail != nil }
            try await WindowSnapshot.shoot(probe.window, behind: "mixed", as: "composer-attachments", dark: dark, frontmost: true) {}
            try await WindowSnapshot.shoot(probe.window, behind: "mixed", as: "composer-receiving", dark: dark, frontmost: true) {
                input.receivingDelay = .zero
                input.pendingIntakes = 1
                await probe.settles { probe.item("放弃接收附件") != nil }
            }
            input.abandonIntakes()
            try await WindowSnapshot.shoot(probe.window, behind: "mixed", as: "composer-drop", dark: dark, frontmost: true) {
                input.setDropTargeted(true)
            }
        }
    }

    private final class Sent { var all: [(String, [InputAttachment], DraftPointingBatch?)] = [] }

    @Test("只有附件没字也能发;发出后清空。打的是命令时附件留着")
    func send() async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let file = try sandbox.file("周报.txt")
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { sent.all.append(($0, $1, $2)) }) { probe in
            let input = probe.controller.input
            await probe.settles { probe.inputView != nil }
            let view = try #require(probe.inputView)
            #expect(probe.item("添加附件") != nil)
            input.attachments = [ComposerAttachment(attachment: .init(path: file.path, name: "周报.txt", kind: .file), origin: file.path)]
            await probe.settles { probe.item("移除 周报.txt") != nil && probe.item("发送")?.isEnabled == true }
            let remove = try #require(probe.item("移除 周报.txt"))
            #expect(remove.frame.width >= 20 && remove.frame.height >= 20)

            probe.window.makeFirstResponder(view)
            view.insertText("/pin", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(probe.controller.composerMenu.state.isOpen)
            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(sent.all.isEmpty && input.attachments.count == 1)

            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(sent.all.map(\.0) == [""] && sent.all.first?.1.map(\.name) == ["周报.txt"])
            #expect(input.attachments.isEmpty)
        }
    }
}

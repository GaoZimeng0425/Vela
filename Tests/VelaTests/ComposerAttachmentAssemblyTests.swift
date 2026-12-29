import AppKit
import Session
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 对话窗口把附件这几样接上了没有
@MainActor
@Suite("附件在对话窗口上的接线", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ComposerAttachmentAssemblyTests {
    private final class Sent { var all: [String] = [] }

    private var held: ComposerAttachment {
        ComposerAttachment(attachment: .init(path: "/没有/周报.txt", name: "周报.txt", kind: .file), origin: "/没有/周报.txt")
    }

    @Test("还在等附件:回车与发送键都发不出去,草稿和附件都在")
    func pendingBlocksSend() async throws {
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { text, _, _ in sent.all.append(text) }) { probe in
            let input = probe.controller.input
            await probe.settles { probe.inputView != nil }
            let view = try #require(probe.inputView)
            input.draft = "看看这个"
            input.attachments = [held]
            input.pendingIntakes = 1
            await probe.settles { probe.item("发送")?.isEnabled == false }
            #expect(probe.item("发送")?.isEnabled == false)
            probe.window.makeFirstResponder(view)
            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(sent.all.isEmpty && input.draft == "看看这个" && input.attachments.count == 1)
            input.pendingIntakes = 0
            #expect(await probe.settles { probe.item("发送")?.isEnabled == true })
        }
    }

    @Test("窗口内容接拖放:承载视图是 ChatHostingView,登记了文件类型")
    func hostRegistersDrops() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            let content = try #require(probe.window.contentView)
            #expect(String(describing: type(of: content)).hasPrefix("ChatHostingView"))
            #expect(content.registeredDraggedTypes.contains(.fileURL))
        }
    }

    @Test("有审批在等就不收附件,选文件面板也不开")
    func coveredRefuses() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            var presented = 0
            probe.controller.chooseFiles = { _, _ in presented += 1 }
            #expect(probe.controller.input.canAccept())
            await probe.ask("t1")
            #expect(!probe.controller.input.canAccept())
            probe.controller.input.pickFiles()
            #expect(presented == 0)
        }
    }

    @Test("加一个不存在的路径:消息列表出一行提示")
    func refusalShowsNotice() async throws {
        let feed = ChatFeed()
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            let missing = URL(fileURLWithPath: "/没有这个目录/周报.txt")
            await TestWaits.value(probe.controller.input.add([.file(missing)]), within: .seconds(20))
            #expect(feed.messages.contains { if case .notice(let text) = $0.kind { text.contains("周报.txt") } else { false } })
        }
    }

    @Test("选文件面板开着时让出 Esc:取消、选定、面板没回话就关窗,都正好还一次")
    func panelYieldsEscape() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            let controller = probe.controller
            var yields: [Bool] = []
            var done: (@MainActor ([URL]?) -> Void)?
            controller.yieldEscape = { yields.append($0) }
            controller.chooseFiles = { _, completion in
                #expect(yields.last == true) // 面板出来之前就让开了
                done = completion
            }
            let chosen = URL(fileURLWithPath: "/没有这个目录/选中的.txt")
            for answer in [nil, [chosen]] {
                yields = []
                controller.input.pickFiles()
                controller.input.pickFiles() // 开着时再点不再开一扇、不多让一次
                done?(answer)
                #expect(yields == [true, false])
            }
            // 选中的走同一条添加路(这个路径不存在,落定后出提示、不进草稿)
            await TestWaits.value(try #require(controller.input.intakeTail), within: .seconds(20))
            yields = []
            controller.input.pickFiles()
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            done?(nil)
            #expect(yields == [true, false])
        }
    }

    @Test("等着的附件出占位块,能点掉;后加的附件滚进看得见的范围")
    func placeholderAndScroll() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            let input = probe.controller.input
            input.receivingDelay = .milliseconds(10)
            input.pendingIntakes = 1
            #expect(await probe.settles { probe.item("放弃接收附件") != nil })
            #expect(probe.item("正在接收附件") != nil)
            input.abandonIntakes()
            #expect(await probe.settles { probe.item("放弃接收附件") == nil })
            input.attachments = (0..<8).map { index in
                ComposerAttachment(attachment: .init(path: "/没有/\(index).txt", name: "附件\(index).txt", kind: .file), origin: "\(index)")
            }
            let width = probe.window.frame.width
            #expect(await probe.settles {
                probe.item("移除 附件7.txt").map { $0.frame.minX >= 0 && $0.frame.maxX <= width } ?? false
            })
        }
    }

    @Test("拖链接(网址加网页位置剪贴的承诺)按文字走;拖图片承诺照收;网址加图的粘贴按图收")
    func textVersusAttachment() throws {
        final class Delegate: NSObject, NSFilePromiseProviderDelegate {
            func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "x" }
            func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                     completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
        }
        let board = NSPasteboard(name: .init("vela.tests.attach.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let delegate = Delegate()
        func drag(_ type: String, text: String?) -> Bool {
            board.clearContents()
            var objects: [any NSPasteboardWriting] = [NSFilePromiseProvider(fileType: type, delegate: delegate)]
            if let text { objects.append(text as NSString) }
            board.writeObjects(objects)
            return AttachmentPasteboard.offers(board, for: .drop)
        }
        #expect(!drag("com.apple.web-internet-location", text: "https://example.com/"))
        #expect(!drag("public.utf8-plain-text", text: "一段话"))
        #expect(drag("public.png", text: "https://example.com/a.png"))
        #expect(drag("com.apple.web-internet-location", text: nil))

        board.clearContents()
        board.setString("https://example.com/a.png", forType: .string)
        board.setData(try AttachmentSandbox.image(), forType: .png)
        #expect(AttachmentPasteboard.sources(on: board, for: .paste).count == 1)
    }
}

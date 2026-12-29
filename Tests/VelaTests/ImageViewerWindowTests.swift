import AppKit
import SessionCore
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 看大图接在对话窗口上:点缩略图开、Esc 让出与归还、来审批与关窗收起、按键不漏进草稿
@MainActor
@Suite("对话窗口看大图", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ImageViewerWindowTests {
    private let root = TestTempRoot.url.appendingPathComponent("viewer-window-\(UUID().uuidString)")

    private final class Record {
        var yields: [Bool] = []
        var revealed: [URL] = []
    }

    private func file(_ name: String, width: Int = 200) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(name)
        let bitmap = NSBitmapImageRep(cgImage: try ViewerImages.bitmap(width: width, height: 100))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    /// 草稿里放几张图,等缩略图都登记好
    private func drafting(_ names: [String], _ body: @MainActor (ChatWindowApprovalProbe, Record, [AttachmentPlace]) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // 名字带「宽」的那张是很宽的图
        let files = try names.map { try file($0, width: $0.hasPrefix("宽") ? 2_000 : 200) }
        try await ChatWindowApprovalProbe.run { probe in
            let record = Record()
            probe.controller.yieldEscape = { record.yields.append($0) }
            probe.controller.gallery.show = { record.revealed.append($0) }
            probe.controller.viewer.reducesMotion = { true }
            await TestWaits.value(probe.controller.input.add(files.map { .file($0) }), within: ChatWindowApprovalProbe.patience)
            let places = probe.controller.input.attachments.map { AttachmentPlace.draft($0.id) }
            await probe.settles { places.allSatisfy { probe.controller.gallery.frameInWindow(of: $0) != nil } }
            try await body(probe, record, places)
        }
    }

    @Test("点缩略图开大图,翻页范围是草稿里的图;移除键照旧")
    func opensFromThumbnail() async throws {
        try await drafting(["一.png", "二.png"]) { probe, _, places in
            try await probe.clickWhenReady("二.png")
            await probe.settles { probe.controller.viewer.isPresented }
            let model = try #require(probe.controller.viewer.model)
            #expect(model.images.map(\.place) == places && model.index == 1)
            probe.controller.viewer.dismissNow()
            try await probe.clickWhenReady("移除 一.png")
            await probe.settles { probe.controller.input.attachments.count == 1 }
            #expect(!probe.controller.viewer.isPresented)
        }
    }

    @Test("后一张是很宽的图:点前一张的右半边开的是前一张,前一张的移除键点得到")
    func wideNeighbor() async throws {
        try await drafting(["一.png", "宽.png"]) { probe, _, places in
            await probe.settles { probe.item("一.png") != nil && probe.item("移除 一.png") != nil }
            let chip = try #require(probe.item("一.png")).frame
            // 移除键骑在右上角,取右半边靠下的地方
            let right = CGRect(x: chip.minX + 40, y: chip.minY + 40, width: 2, height: 2)
            probe.click(.init(text: "", frame: right, isEnabled: true))
            await probe.settles { probe.controller.viewer.isPresented }
            #expect(probe.controller.viewer.model?.current.place == places[0])
            probe.controller.viewer.dismissNow()
            try await probe.clickWhenReady("移除 一.png")
            await probe.settles { probe.controller.input.attachments.map(\.attachment.name) == ["宽.png"] }
        }
    }

    @Test("窗口没了键盘就还 Esc,回来再让;收掉时只在让着时还")
    func yieldsOnlyWhileKey() async throws {
        try await drafting(["一.png"]) { probe, record, places in
            let note = Notification(name: NSWindow.didResignKeyNotification, object: probe.window)
            probe.controller.windowDidBecomeKey(note)
            #expect(record.yields.isEmpty)
            probe.controller.gallery.open(places[0])
            probe.controller.windowDidResignKey(note)
            #expect(record.yields == [true, false])
            probe.controller.windowDidBecomeKey(note)
            probe.controller.windowDidBecomeKey(note)
            #expect(record.yields == [true, false, true])
            probe.controller.viewer.dismissNow()
            #expect(record.yields == [true, false, true, false])
            probe.controller.gallery.open(places[0])
            probe.controller.windowDidResignKey(note)
            probe.controller.viewer.dismissNow()
            #expect(record.yields == [true, false, true, false, true, false])
        }
    }

    @Test("开着时打字、回车、⌘V 都落不到草稿上;Esc 关掉,让出与归还各一次")
    func keysStayInViewer() async throws {
        try await drafting(["一.png"]) { probe, record, places in
            probe.controller.input.draft = "草稿"
            await probe.settles { probe.inputView?.string == "草稿" }
            probe.window.makeFirstResponder(probe.inputView)
            probe.controller.gallery.open(places[0])
            await probe.settles { probe.window.firstResponder is ImageViewerEventView }
            #expect(!probe.controller.input.canAccept())
            probe.press(.enter)
            probe.press(.space)
            #expect(probe.controller.input.draft == "草稿" && probe.inputView?.string == "草稿")
            #expect(probe.controller.input.attachments.count == 1)
            NSApp.sendEvent(try key("\u{1B}", in: probe.window))
            await probe.settles { !probe.controller.viewer.isPresented }
            #expect(record.yields == [true, false])
            #expect(probe.window.firstResponder === probe.inputView && probe.controller.input.canAccept())
        }
    }

    @Test("来审批立刻收起并归还 Esc;有审批在等时点了不开")
    func approvalDismisses() async throws {
        try await drafting(["一.png"]) { probe, record, places in
            probe.controller.gallery.open(places[0])
            #expect(probe.controller.viewer.isPresented)
            await probe.ask("t1")
            await probe.settles { !probe.controller.viewer.isPresented }
            #expect(record.yields == [true, false] && probe.window.isMovable)
            probe.controller.gallery.open(places[0])
            #expect(!probe.controller.viewer.isPresented && record.yields == [true, false])
        }
    }

    @Test("关窗:直接收掉,没有残留的层,isMovable 与 Esc 都还回去")
    func closingWindow() async throws {
        try await drafting(["一.png"]) { probe, record, places in
            probe.controller.gallery.open(places[0])
            #expect(!probe.window.isMovable)
            probe.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: probe.window))
            #expect(!probe.controller.viewer.isPresented && probe.window.isMovable)
            #expect(probe.window.contentView?.superview?.subviews.contains { $0 is ImageViewerHostView } == false)
            #expect(record.yields == [true, false])
        }
    }

    @Test("大图底部与读屏的「在访达中显示」定位原文件")
    func reveal() async throws {
        try await drafting(["一.png"]) { probe, record, places in
            probe.controller.gallery.open(places[0])
            await probe.settles { probe.controller.viewer.model?.revealable != nil }
            probe.controller.viewer.model?.reveal()
            _ = await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { !record.revealed.isEmpty }
            #expect(record.revealed.map(\.lastPathComponent) == ["一.png"])
        }
    }

    @Test("气泡里:图片点开大图,只翻同一条消息里的;文件点了仍是访达")
    func bubbles() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try file("stored.png")
        let note = root.appendingPathComponent("说明.txt")
        try Data("x".utf8).write(to: note)
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let inbox = try registry.register(InboxProjection())
        let chat = try registry.register(ChatProjection())
        let session = try store.create("viewer-\(UUID().uuidString.prefix(8))")
        func attached(_ name: String, path: String, kind: InputAttachment.Kind) -> ContentBlock {
            InputAttachment(path: path, name: name, kind: kind).block(image: kind == .image ? "s.jpg" : nil)
        }
        let messages = [
            [attached("甲.png", path: stored.path, kind: .image), attached("乙.png", path: stored.path, kind: .image),
             attached("说明.txt", path: note.path, kind: .file)],
            [attached("丙.png", path: stored.path, kind: .image)],
        ]
        for (number, blocks) in messages.enumerated() {
            let said = EventInputLabel.render(source: .text, title: "u\(number)",
                                              body: PointingMessage.render(transcript: "看看", pointed: []))
            let message = UserMessage(id: "u\(number)", content: [.text(TextBlock(text: said))] + blocks, source: .user)
            try session.append(.agentInboxSpliced(InboxSplice(target: .nextTurn, start: 0, inserted: [message])))
        }
        let feed = ChatFeed()
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)

        try await ChatWindowApprovalProbe.reading {
            let suite = "vela.tests.viewer.\(UUID().uuidString)"
            defer { UserDefaults().removePersistentDomain(forName: suite) }
            let controller = ChatWindowController(feed: feed, voice: ChatWindowFixture.makeVoice(),
                                                  pinDefaults: UserDefaults(suiteName: suite)!,
                                                  store: ChatWindowFixture.sandboxStore(),
                                                  attachmentImage: { _, _ in stored }, onSend: { _, _, _ in })
            var revealed: [URL] = []
            controller.gallery.show = { revealed.append($0) }
            controller.viewer.reducesMotion = { true }
            let window = controller.makeWindow()
            defer {
                window.close()
                UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow")
            }
            window.delegate = nil
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            @MainActor func item(_ text: String) -> ChatWindowApprovalProbe.Item? {
                window.contentView?.layoutSubtreeIfNeeded()
                return ChatWindowApprovalProbe.items(in: window).first { $0.text == text }
            }
            @MainActor func wait(_ condition: @MainActor () -> Bool) async {
                _ = await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(50), condition)
            }
            // 画面解出来之后那一块才是图的大小(100×50),之前是图标加名字那一块
            await wait { ["甲", "乙", "丙"].allSatisfy { abs((item("附件 \($0).png")?.frame.height ?? 0) - 50) < 1 } }

            // 文件那一块要等查完盘才是按钮:点到有动静为止
            await wait {
                if revealed.isEmpty, let note = item("附件 说明.txt") { ChatWindowApprovalProbe.click(note, in: window) }
                return !revealed.isEmpty
            }
            #expect(Set(revealed.map(\.lastPathComponent)) == ["说明.txt"] && !controller.viewer.isPresented)

            ChatWindowApprovalProbe.click(try #require(item("附件 乙.png")), in: window)
            await wait { controller.viewer.isPresented }
            let model = try #require(controller.viewer.model)
            #expect(model.images.map(\.name) == ["甲.png", "乙.png"] && model.index == 1)

            // 换了一场对话:大图自己收起,不留层
            try feed.follow(store.create("viewer-next-\(UUID().uuidString.prefix(8))"), chat: chat, inbox: inbox, registry: registry)
            await wait { !controller.viewer.isPresented }
            #expect(window.contentView?.superview?.subviews.contains { $0 is ImageViewerHostView } == false)
        }
    }

    private func key(_ characters: String, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 53))
    }
}

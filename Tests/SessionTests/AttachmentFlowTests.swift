import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 用户随话附的文件走主 Agent 这一路:写进正文与内容块、图存进会话目录、存不下时照常收下、换对话时图跟着搬
@MainActor
@Suite("附件走主 Agent", .timeLimit(.minutes(1)))
struct AttachmentFlowTests {
    private static let jpeg = Data([0xFF, 0xD8, 0xFF])

    private static func attachment(_ path: String, _ kind: InputAttachment.Kind = .image, jpeg: Data? = jpeg,
                                   problem: String? = nil) -> PreparedAttachment {
        PreparedAttachment(attachment: InputAttachment(path: path, name: (path as NSString).lastPathComponent, kind: kind),
                           jpeg: jpeg, problem: problem)
    }

    private static func input(_ n: Int, _ text: String, _ attachments: [PreparedAttachment]) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: text, attachments: attachments)
    }

    private static func firstImages(_ request: ModelRequest?) -> (String, [UserImage])? {
        for item in request?.items ?? [] {
            if case .userWithImages(let text, let images) = item { return (text, images) }
        }
        return nil
    }

    private static func firstText(_ request: ModelRequest?) -> String? {
        for item in request?.items ?? [] {
            if case .user(let text) = item { return text }
        }
        return nil
    }

    @Test("空闲时发的图:正文列出绝对路径,图进请求,附件块与图片块都入账")
    func imageReachesRequest() async throws {
        let (sessions, root) = try tempSessions("attach-send")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let runner = makeMainRunner(model, sessions: sessions)
        runner.receive(Self.input(1, "看图", [Self.attachment("/tmp/a.png"),
                                            Self.attachment("/tmp/合同.pdf", .file, jpeg: nil),
                                            Self.attachment("/tmp/素材", .folder, jpeg: nil)]))
        await runner.settle()
        let sent = try #require(Self.firstImages(model.requests.first))
        #expect(sent.0 == "〔打字 · event:1〕\n用户说:「看图」\n用户附上的文件:\n- 图片 /tmp/a.png\n- 文件 /tmp/合同.pdf\n- 文件夹 /tmp/素材")
        #expect(sent.1 == [UserImage(name: "event-1-1.jpg", jpeg: Self.jpeg)])
        let session = try #require(runner.session)
        let logged = session.snapshotEvents().compactMap { event -> [ContentBlock]? in
            if case .userMessage(let message) = event.data, message.id == "event:1" { return message.content }
            return nil
        }
        let chat = try #require(logged.first).compactMap(ChatAttachment.init)
        #expect(chat.map(\.image) == ["event-1-1.jpg", nil, nil])
        #expect(chat.map(\.file.kind) == [.image, .file, .folder])
    }

    @Test("图存不下(不落盘):照常收下,那一行写明,不出图片块,列表有提示")
    func imageNotStored() async throws {
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let feed = ChatFeed()
        let runner = makeMainRunner(model, sessions: AgentSessions(), feed: feed)
        #expect(runner.receive(Self.input(1, "看图", [Self.attachment("/tmp/a.png")])))
        await runner.settle()
        #expect(Self.firstImages(model.requests.first) == nil)
        #expect(Self.firstText(model.requests.first)?.hasSuffix("- 图片 /tmp/a.png(画面没带上:图没存下)") == true)
        #expect(feed.messages.contains { $0.kind == .notice("画面没带上:a.png(图没存下)。话照常发了") })
    }

    @Test("画面没取出来的:原因写在那一行末尾")
    func problemIsWritten() {
        let input = Self.input(1, "看", [Self.attachment("/tmp/b.svg", jpeg: nil, problem: "画面没带上:图片解不开")])
        let content = MainAgentRunner.content(of: input) { _, _ in }
        #expect(SessionRequestAssembly.text(of: content).hasSuffix("- 图片 /tmp/b.svg(画面没带上:图片解不开)"))
        #expect(SessionRequestAssembly.imageName(of: content) == nil)
    }

    @Test("换对话时没读的输入带着图搬过去;读不到旧图时话照搬,写明要读哪个文件", arguments: [true, false])
    func imagesMoveWithUnreadInputs(copies: Bool) throws {
        let input = Self.input(1, "看图", [Self.attachment("/tmp/a.png")])
        let message = UserMessage(id: input.id, content: MainAgentRunner.content(of: input) { _, _ in }, source: .user)
        var saved: [String] = []
        let moved = MainAgentRunner.moving(message, load: { _ in copies ? Self.jpeg : nil }, save: { _, name in saved.append(name) })
        #expect(moved.id == message.id)
        if copies {
            #expect(moved.content == message.content && saved == ["event-1-1.jpg"])
        } else {
            #expect(SessionRequestAssembly.imageName(of: moved.content) == nil)
            #expect(moved.content.compactMap(ChatAttachment.init).map(\.image) == [nil])
            #expect(SessionRequestAssembly.text(of: moved.content).hasSuffix("- 画面没带过来,要看用 read_image 读:/tmp/a.png"))
            #expect(saved.isEmpty)
        }
    }

    @Test("换对话时旧图读不到:这句和后面几句都搬过去")
    func startOverCarriesPastALostImage() async throws {
        let (sessions, root) = try tempSessions("attach-carry-lost")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "旧"), AssistantMessage(text: "新"), AssistantMessage(text: "再")])
        let runner = makeMainRunner(model, sessions: sessions)
        runner.receive(Self.input(1, "旧话", []))
        await runner.settle()
        let old = try #require(runner.session)
        runner.onStartOverClaimed = {
            runner.receive(Self.input(2, "看图", [Self.attachment("/tmp/a.png")]))
            runner.receive(Self.input(3, "后面那句", []))
            let image = sessions.imageURL(name: "event-2-1.jpg", session: old.id)
            if let image { try? FileManager.default.removeItem(at: image) }
        }
        #expect(await runner.startOver() == .done)
        await runner.settle()
        let fresh = try #require(runner.session)
        let carried = fresh.snapshotEvents().compactMap { event -> UserMessage? in
            if case .userMessage(let message) = event.data, message.source == .user { return message }
            return nil
        }
        #expect(carried.map(\.id) == ["event:2", "event:3"])
        let first = try #require(carried.first)
        #expect(SessionRequestAssembly.text(of: first.content).hasSuffix("要看用 read_image 读:/tmp/a.png"))
    }

    @Test("重启后没读的带图输入仍进请求")
    func unreadImageSurvivesRestart() async throws {
        let (sessions, root) = try tempSessions("attach-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions)
        first.receive(Self.input(1, "旧话", []))
        await first.settle()
        // 收下了、没读到进程就没了:直接放进收件口,不开运行
        let session = try #require(first.session)
        let content = MainAgentRunner.content(of: Self.input(2, "看图", [Self.attachment("/tmp/a.png")])) {
            _ = try sessions.images.put($0, session: session.id, name: $1)
        }
        try #require(first.inbox).append(.nextTurn, UserMessage(id: "event:2", content: content, source: .user))
        await first.flush()
        await sessions.retire(session) // 落盘并放开(模拟进程退出)
        let model = LedgerScriptedModel([AssistantMessage(text: "看到了")])
        let second = makeMainRunner(model, sessions: try AgentSessions(root: root) { _ in })
        await second.recover()
        second.beginServing()
        await second.settle()
        let items = try #require(model.requests.last).items
        let images = items.flatMap { item -> [UserImage] in
            if case .userWithImages(_, let images) = item { return images }
            return []
        }
        #expect(images.map(\.jpeg) == [Self.jpeg])
    }

    @Test("附件块经 JSON 编解码读得回来", arguments: [String?.some("event-1-1.jpg"), nil])
    func blockRoundTrips(image: String?) throws {
        let attachment = InputAttachment(path: "/tmp/a.png", name: "a.png", kind: .image)
        let data = try JSONEncoder().encode(attachment.block(image: image))
        #expect(ChatAttachment(try JSONDecoder().decode(ContentBlock.self, from: data))
            == ChatAttachment(file: attachment, image: image))
    }

    @Test("换对话的间隙里来的带图的话:图跟着搬到新的一场,仍进请求")
    func startOverCarriesImages() async throws {
        let (sessions, root) = try tempSessions("attach-carry")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "旧"), AssistantMessage(text: "新")])
        let runner = makeMainRunner(model, sessions: sessions)
        runner.receive(Self.input(1, "旧话", []))
        await runner.settle()
        let old = try #require(runner.session)
        // 重新开始已占位、还没做完:这句先落在旧的一场,再被搬走
        runner.onStartOverClaimed = { runner.receive(Self.input(2, "看图", [Self.attachment("/tmp/a.png")])) }
        #expect(await runner.startOver() == .done)
        await runner.settle()
        let fresh = try #require(runner.session)
        #expect(fresh !== old)
        #expect(sessions.images.get("event-2-1.jpg", session: fresh.id) == Self.jpeg)
        #expect(Self.firstImages(model.requests.last)?.1.map(\.jpeg) == [Self.jpeg])
    }

    @Test("带附件段的正文只取原话,空正文是空串而不是认不出")
    func saidStopsBeforeAttachments() {
        #expect(ChatFeed.said(in: "用户说:「看」\n用户附上的文件:\n- 图片 /a") == "看")
        #expect(ChatFeed.said(in: "用户说:「」\n用户附上的文件:\n- 图片 /a") == "")
    }

    @Test("投影的行带附件;旧缓存行没有这个键照样解得开")
    func projectionRows() throws {
        var script = try ChatScript()
        let input = Self.input(1, "看图", [Self.attachment("/tmp/a.png")])
        try script.inbox.append(.nextTurn, UserMessage(id: input.id, content: MainAgentRunner.content(of: input) { _, _ in },
                                                       source: .user))
        script.state = try script.projection.apply(script.state, event: script.session.snapshotEvents().last!)
        let row = try #require(script.state.rows.first)
        #expect(row.kind == .user("看图", .text))
        #expect(row.attachments == [ChatAttachment(file: InputAttachment(path: "/tmp/a.png", name: "a.png", kind: .image),
                                                   image: "event-1-1.jpg")])
        let old = #"{"id":0,"kind":\#(String(decoding: try JSONEncoder().encode(row.kind), as: UTF8.self))}"#
        #expect(try JSONDecoder().decode(ChatRow.self, from: Data(old.utf8)).attachments == nil)
    }

    @Test("只附了文件没打字的对话,标题写附了什么")
    func titleForAttachmentOnly() async throws {
        // 投影缓存按键名抹密钥:附件的 path、name 不在名单里,标题照样认得出文件名
        let (sessions, root) = try tempSessions("attach-title", textRedactor: { $0.replacingOccurrences(of: "a.png", with: "X") })
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions)
        runner.receive(Self.input(1, "", [Self.attachment("/tmp/a.png")]))
        await runner.settle()
        await runner.flush()
        _ = await runner.startOver()
        #expect(await runner.resumableConversations().first?.firstSaid == "附件:a.png")
    }
}

import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 用户随话附的图(对话窗口的附件):折历史、记账、入账与钩子载荷
@Suite("用户附图", .timeLimit(.minutes(1)))
struct UserImageTests {
    private func imageBlock(_ name: String) -> ContentBlock {
        .image(ImageBlock(attachment: ImageAttachmentRef(attachmentId: name, mediaType: "image/jpeg", bytes: 1, width: 0, height: 0)))
    }

    private func say(_ text: String, images: [String], into session: SessionLog) throws {
        try session.append(.userMessage(UserMessage(
            id: UUID().uuidString, content: [.text(TextBlock(text: text))] + images.map(imageBlock), source: .user)), surfaceOp: .append)
    }

    private func store(_ names: [String], session: SessionLog) throws -> InMemorySessionImages {
        let images = InMemorySessionImages()
        for name in names { try images.put(Data(name.utf8), session: session.id, name: name) }
        return images
    }

    @Test("带图的用户消息折成带图的条目,字节按名字取回;取不回的也留名记账")
    func foldsUserImages() throws {
        let session = try SessionLog(id: "user-images")
        try say("看看", images: ["a.jpg", "lost.jpg"], into: session)
        let history = try SessionRequestAssembly.history(of: session, images: try store(["a.jpg"], session: session))
        #expect(history.items == [.userWithImages("看看", [UserImage(name: "a.jpg", jpeg: Data("a.jpg".utf8)),
                                                         UserImage(name: "lost.jpg", jpeg: nil)])])
    }

    @Test("历史只带最近 8 张:更早的不进条目,一张不剩的那条是普通用户消息;复原旧请求同一个张数")
    func keepsLatestEight() throws {
        let session = try SessionLog(id: "eight")
        let names = (1...9).map { "\($0).jpg" }
        try say("第一句", images: [names[0]], into: session)
        try say("第二句", images: Array(names[1...]), into: session)
        let history = try SessionRequestAssembly.history(of: session, images: try store(names, session: session))
        #expect(history.items.first == .user("第一句"))
        guard case .userWithImages(_, let kept) = history.items.last else { Issue.record("应当带图"); return }
        #expect(kept.map(\.name) == Array(names[1...]))
        let before = try SessionRequestAssembly.items(before: try SessionSeq(session.seq.value), in: session)
        #expect(before == [.user("第一句"), .userWithImages("第二句", kept.map { UserImage(name: $0.name, jpeg: nil) })])
    }

    @Test("总字节到上限:新的带上,装不下的那张往前全不带;复原旧请求同一批", arguments: [false, true])
    func keepsWithinByteLimit(oneTooBig: Bool) throws {
        let session = try SessionLog(id: "bytes")
        let big = SessionRequestAssembly.userImageByteLimit
        func block(_ name: String, _ bytes: Int) -> ContentBlock {
            .image(ImageBlock(attachment: ImageAttachmentRef(attachmentId: name, mediaType: "image/jpeg", bytes: bytes,
                                                             width: 0, height: 0)))
        }
        let newest = oneTooBig ? big + 1 : big / 2
        for (text, blocks) in [("旧", [block("a", 1)]), ("中", [block("b", big / 2 + 1)]), ("新", [block("c", newest)])] {
            try session.append(.userMessage(UserMessage(id: text, content: [.text(TextBlock(text: text))] + blocks,
                                                        source: .user)), surfaceOp: .append)
        }
        let history = try SessionRequestAssembly.history(of: session, images: try store(["a", "b", "c"], session: session))
        let kept: [ConversationItem] = oneTooBig ? [.user("旧"), .user("中"), .user("新")]
            : [.user("旧"), .user("中"), .userWithImages("新", [UserImage(name: "c", jpeg: Data("c".utf8))])]
        #expect(history.items == kept)
        let before = try SessionRequestAssembly.items(before: try SessionSeq(session.seq.value), in: session)
        // 复原的是最后那条之前的请求:那时最新的是「中」
        #expect(before == [.userWithImages("旧", [UserImage(name: "a", jpeg: nil)]),
                           .userWithImages("中", [UserImage(name: "b", jpeg: nil)])])
    }

    @Test("观察的图不占用户附图的名额")
    func observationDoesNotCount() throws {
        let session = try SessionLog(id: "observation-slot")
        let names = (1...8).map { "\($0).jpg" }
        try say("八张", images: names, into: session)
        try session.append(.userMessage(UserMessage(
            id: "o", content: SessionRequestAssembly.observationContent(text: "屏幕", image: "shot.jpg"),
            source: .runtimeContext(RuntimeContextMessageSource()))), surfaceOp: .append)
        let history = try SessionRequestAssembly.history(of: session, images: try store(names + ["shot.jpg"], session: session))
        guard case .userWithImages(_, let kept) = history.items.first else { Issue.record("应当带图"); return }
        #expect(kept.count == 8)
    }

    @Test("记账按张数算,不看字节取没取到")
    func estimatesByCount() {
        let estimator = TokenEstimator(asciiCharsPerToken: 3, imageTokens: 100, messageOverheadTokens: 0)
        let item = ConversationItem.userWithImages("中文", [UserImage(name: "a", jpeg: nil), UserImage(name: "b", jpeg: Data([1]))])
        #expect(estimator.tokens(of: item) == 202)
    }

    @Test("开场与插队入账后,图片块与附件块都在")
    func loopKeepsBlocks() async throws {
        let attachment = ContentBlock.unknown(type: "vela/attachment", fields: .object([
            "type": .string("vela/attachment"), "path": .string("/tmp/a.png"),
        ]))
        let content: [ContentBlock] = [.text(TextBlock(text: "看图")), attachment, imageBlock("a.jpg")]
        let world = try makeWorld()
        let steered: [ContentBlock] = [.text(TextBlock(text: "再看")), attachment, imageBlock("b.jpg")]
        let model = ScriptedLoopModel([.call("c1", "look"), .say("好")])
        model.onStep = { step in
            if step == 1 { try? world.inbox.append(.nextStep, UserMessage(id: "s", content: steered, source: .user)) }
        }
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["look"]), sensors: nil, system: "sys", inbox: world.inbox)
        _ = try await loop.run(world.session, opening: [OpeningInput(id: "e1", content: content)])
        let logged = world.session.events(of: "user/message").compactMap { event -> [ContentBlock]? in
            if case .userMessage(let message) = event.data { return message.content }
            return nil
        }
        #expect(logged == [content, steered])
    }

    @Test("钩子载荷只给张数,不塞图的字节")
    func hookPayloadHasCountOnly() {
        let request = ModelRequest(system: "s", items: [.userWithImages("看", [UserImage(name: "a", jpeg: Data([1, 2, 3]))])])
        let payload = RequestWillSend(step: 1, request: request, controls: RequestControls()).hookInput
        let item = payload["request"]?["items"]
        #expect(item == .array([.object(["role": .string("user"), "text": .string("看"), "images": .number(1)])]))
    }

    @Test("旧的 .user 编码逐字不变,照样能解")
    func oldUserEncodingUnchanged() throws {
        let old = #"{"user":{"_0":"你好"}}"#
        #expect(try JSONDecoder().decode(ConversationItem.self, from: Data(old.utf8)) == .user("你好"))
        let encoded = try JSONEncoder().encode(ConversationItem.user("你好"))
        #expect(String(decoding: encoded, as: UTF8.self) == old)
    }

    @Test("开场输入的正文是文本块相接,只给文字时照旧一个文本块")
    func openingText() {
        #expect(OpeningInput(id: nil, text: "任务").content == [.text(TextBlock(text: "任务"))])
        #expect(OpeningInput(id: nil, content: [imageBlock("a"), .text(TextBlock(text: "看"))]).text == "看")
    }
}

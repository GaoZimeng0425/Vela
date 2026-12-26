import Combine
import SessionCore
import Testing
@testable import Session

/// 备料中的临时行换成真的那一行
@MainActor
@Suite("备料行的撤换", .timeLimit(.minutes(1)))
struct ChatFeedPreparingTests {
    @Test("收下之后撤临时行:同一次上屏里换成真的那一行,中间没有「两行都没有」或「两行都有」")
    func swapsInOneRender() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let inbox = try registry.register(InboxProjection())
        let chat = try registry.register(ChatProjection())
        let session = try store.create("preparing")
        let feed = ChatFeed()
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
        let row = feed.addPreparingInput(text: "带图的一句", source: .text, attachments: [], mark: .pending)
        var counts: [Int] = []
        let watch = feed.$messages.sink { counts.append($0.count) }
        defer { watch.cancel() }
        let body = EventInputLabel.render(source: .text, title: "u", body: PointingMessage.render(transcript: "带图的一句", pointed: []))
        try SessionCore.AgentInbox(session: session, handle: inbox)
            .append(.nextTurn, UserMessage(id: "event:1", content: [.text(TextBlock(text: body))], source: .user))
        feed.removeLocalRow(row)
        #expect(counts.allSatisfy { $0 == 1 }, "\(counts)")
        #expect(feed.messages.count == 1 && feed.messages[0].id != row)
    }
}

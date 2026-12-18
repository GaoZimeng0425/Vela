import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 事件日志 → 请求的换算(乙评审指出的那一处):面上空内容的回复不产消息、但占面上的位置,不能让之后的请求都折不出历史
@Suite("请求装配", .timeLimit(.minutes(1)))
struct RequestAssemblyTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    @Test("模型回了一条没字也没调用的回复(那一步只承载用量):之后的请求照常折出历史,那条空回复不进历史")
    func emptyReplyDoesNotPoisonHistory() throws {
        let session = try SessionLog(id: "empty-reply")
        try session.append(.userMessage(UserMessage(id: "u1", content: [.text(TextBlock(text: "你好"))], source: .user)), surfaceOp: .append)
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "a1", content: [], source: ModelMessageSource(provider: "p", model: "m")),
            stream: [])), surfaceOp: .append)
        try session.append(.userMessage(UserMessage(id: "u2", content: [.text(TextBlock(text: "还在吗"))], source: .user)), surfaceOp: .append)
        let history = try SessionRequestAssembly.history(of: session, images: NoSessionImages())
        #expect(history.items == [.user("你好"), .user("还在吗")])
        #expect(history.seqs.count == 2)
    }
}

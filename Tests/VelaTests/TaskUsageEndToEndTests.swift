import Foundation
import Testing
import AgentCore
import SessionCore
import TaskBoard
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 用量端到端的一段:运行器把这次运行账上各条回复的用量累加(TokenUsage.sum)→ 结果事件正文带上 →
/// 看板读回 TaskCard.usage(ADR-0026 第 3 节、第 14 节欠下的端到端)。
/// 这里只钉接缝,账用手工摆进会话日志的事件构造(ADR-0033 第 11.6 节);走真循环(回复挂账 → 运行器合计 → 结果)的
/// 端到端在 `LoopWiringTests` 的「一次运行的用量(端到端)」
@MainActor
@Suite("用量:运行器累加到看板", .timeLimit(.minutes(1)))
struct TaskUsageEndToEndTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias TokenUsage = AgentCore.TokenUsage

    @Test("运行器累加 → 结果事件正文 → 看板的卡上读回同一个数")
    func runnerSumFlowsToCard() throws {
        let sessions = AgentSessions()
        let session = try sessions.create(kind: AgentSessions.taskKind)
        try session.append(.userMessage(UserMessage(id: "u1", content: [.text(TextBlock(text: "整理桌面图片"))], source: .user)),
                           surfaceOp: .append)
        let withCall = SessionCore.AssistantMessage(
            id: "m1",
            content: [ContentBlock.toolCall(ToolCallBlock(id: "c1", name: "look", arguments: "{}"))],
            source: ModelMessageSource(provider: "p", model: "m"))
        try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: withCall, stream: [],
                                                                 usage: SessionRequestAssembly.usage(
                                                                    TokenUsage(input: 100, output: 20, cachedInput: 60, total: 120)))),
                           surfaceOp: .append)
        try session.append(.toolResult(ToolResultData(turn: 1, step: 1, message: ToolResultMessage(
            id: "r1", content: [.text(TextBlock(text: "看到了"))],
            source: ToolMessageSource(callId: "c1"), toolCallId: "c1"))), surfaceOp: .append)
        let closing = SessionCore.AssistantMessage(
            id: "m2", content: [ContentBlock.text(TextBlock(text: "整理好了"))],
            source: ModelMessageSource(provider: "p", model: "m"))
        try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 2, message: closing, stream: [],
                                                                 usage: SessionRequestAssembly.usage(
                                                                    TokenUsage(input: 50, output: 10, cachedInput: 30, total: 60)))),
                           surfaceOp: .append)
        let sum = try #require(WorkerAgentRunner.usageSum(in: session))
        #expect(sum == TokenUsage(input: 150, output: 30, cachedInput: 90, total: 180))
        let result = WorkerTaskResult(outcome: .completed(conclusion: "整理好了"), journalID: "j", noticesRead: 0,
                                      noticesUnread: 0, usage: sum)
        let event = WorkerAgentPool.resultEvent("t1", result: result)
        // 看板按同一个形状读结果事件的正文(TaskBoard 的读法)
        let body = try TaskEventBody.decode(TaskEventBody.Completed.self, from: JSONEncoder().encode(event.body))
        #expect(body.conclusion == "整理好了")
        #expect(body.usage == TaskTokenUsage(input: 150, output: 30, cachedInput: 90, total: 180))
        // 可选的两项有一边没报:合计里不算,卡上也没有
        let bare = WorkerTaskResult(outcome: .failed(.error, detail: "坏了"), journalID: nil, noticesRead: 0,
                                    noticesUnread: 0, usage: TokenUsage(input: 5, output: 1, total: 6))
        let failed = WorkerAgentPool.resultEvent("t2", result: bare)
        let failedBody = try TaskEventBody.decode(TaskEventBody.Failed.self, from: JSONEncoder().encode(failed.body))
        #expect(failedBody.reason == "error" && failedBody.usage == TaskTokenUsage(input: 5, output: 1, total: 6))
        // 没有用量:正文里不写这一项
        let plain = WorkerTaskResult(outcome: .completed(conclusion: "好"), journalID: nil, noticesRead: 0, noticesUnread: 0)
        let plainBody = try TaskEventBody.decode(TaskEventBody.Completed.self,
                                                 from: JSONEncoder().encode(WorkerAgentPool.resultEvent("t3", result: plain).body))
        #expect(plainBody.usage == nil)
    }
}

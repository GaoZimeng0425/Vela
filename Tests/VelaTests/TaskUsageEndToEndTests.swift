import Foundation
import Testing
import AgentCore
import TaskBoard
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 用量端到端的一段:运行器把这次运行账上各条回复的用量累加(TokenUsage.sum)→ 结果事件正文带上 →
/// 看板读回 TaskCard.usage(ADR-0026 第 3 节、第 14 节欠下的端到端)。
/// 这里只钉接缝,账用手工构造的;走真循环(回复挂账 → 运行器合计 → 结果)的端到端在 `LoopWiringTests` 的「一次运行的用量(端到端)」
@MainActor
@Suite("用量:运行器累加到看板", .timeLimit(.minutes(1)))
struct TaskUsageEndToEndTests {
    @Test("运行器累加 → 结果事件正文 → 看板的卡上读回同一个数")
    func runnerSumFlowsToCard() throws {
        let entries = [
            LedgerEntry(seq: 1, kind: .item(.user("整理桌面图片"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "look", arguments: .object([:]))])), .append),
                        usage: TokenUsage(input: 100, output: 20, cachedInput: 60, total: 120)),
            LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "c1", name: "look", result: .success("看到了")), .append)),
            LedgerEntry(seq: 4, kind: .item(.assistant(AssistantMessage(text: "整理好了")), .append),
                        usage: TokenUsage(input: 50, output: 10, cachedInput: 30, total: 60)),
        ]
        let ledger = try Conversation(entries: entries)
        let sum = try #require(WorkerAgentRunner.usageSum(of: ledger))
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

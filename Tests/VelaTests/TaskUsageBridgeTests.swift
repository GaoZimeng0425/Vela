import AgentCore
import Foundation
import Testing
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 任务结果事件里的用量正文与新的失败原因文案(ADR-0026 第 3 节、4.2)。这一批只透传,卡上还不显示
@MainActor
@Suite("任务结果里的用量", .timeLimit(.minutes(5)))
struct TaskUsageBridgeTests {
    @Test("用量写进结果事件,看板按同一个形状读回来;没报的可选项不写")
    func usageJSONRoundTrip() throws {
        let usage = TokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150)
        let data = try JSONEncoder().encode(WorkerAgentPool.usageJSON(usage))
        #expect(try JSONDecoder().decode(TaskTokenUsage.self, from: data)
            == TaskTokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150))
        let bare = try JSONEncoder().encode(WorkerAgentPool.usageJSON(TokenUsage(input: 1, output: 2)))
        let object = try #require(JSONSerialization.jsonObject(with: bare) as? [String: Any])
        #expect(object["input"] as? Int == 1 && object["total"] as? Int == 3)
        #expect(object["cachedInput"] == nil && object["reasoningOutput"] == nil)
    }

    @Test("失败原因「输出被截断」的人话:任务面板与主 Agent 转述任务结果的两处都有")
    func truncatedLabel() {
        #expect(TaskFeedBridge.failure(.truncated, detail: nil) == "输出被截断")
        #expect(MainAgentPort.reasonText("truncated") == "输出被截断")
    }

    @Test("带用量的结果交出去:结果事件的正文里就有,看板按同一个形状读回(完成、失败两种结果)")
    func resultEventCarriesUsage() throws {
        let usage = TokenUsage(input: 120, output: 30, cachedInput: 80, total: 150)
        let read = TaskTokenUsage(input: 120, output: 30, cachedInput: 80, total: 150)
        let completed = WorkerAgentPool.resultEvent("t1", result: WorkerTaskResult(
            outcome: .completed(conclusion: "好了"), journalID: "j", noticesRead: 0, noticesUnread: 0, usage: usage))
        #expect(completed.type == "task.completed")
        let completedBody = try TaskEventBody.decode(TaskEventBody.Completed.self, from: JSONEncoder().encode(completed.body))
        #expect(completedBody.conclusion == "好了" && completedBody.usage == read)
        let failed = WorkerAgentPool.resultEvent("t2", result: WorkerTaskResult(
            outcome: .failed(.truncated, detail: "写到一半"), journalID: nil, noticesRead: 0, noticesUnread: 0, usage: usage))
        #expect(failed.type == "task.failed")
        let failedBody = try TaskEventBody.decode(TaskEventBody.Failed.self, from: JSONEncoder().encode(failed.body))
        #expect(failedBody.reason == "truncated" && failedBody.detail == "写到一半" && failedBody.usage == read)
    }
}

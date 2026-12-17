import Foundation
import Testing
import AgentCore
@testable import TaskBoard
@testable import Vela

/// 任务结果事件里的用量正文与新的失败原因文案(ADR-0026 第 3 节、4.2)。这一批只透传,卡上还不显示
@MainActor
@Suite("任务结果里的用量")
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

    @Test("失败原因「输出被截断」的人话")
    func truncatedLabel() {
        #expect(TaskFeedBridge.failure(.truncated, detail: nil) == "输出被截断")
    }
}

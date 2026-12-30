import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 工具声明了 toast(ADR-0062):主 Agent 调用它时状态浮窗出一句告知,`{参数}` 换成这次的值
@MainActor
@Suite("工具的 toast", .timeLimit(.minutes(5)))
struct ToolToastTests {
    /// 记下浮窗收到的告知
    @MainActor
    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        var informed: [String] = []
        func show(_: SessionPhase) {}
        func inform(_ text: String) { informed.append(text) }
    }

    /// 一个声明了 toast、一个没声明
    final class Noting: ToolExecuting, @unchecked Sendable {
        let specs = [
            ToolSpec(name: "note_it", description: "d", parameters: [], needsFreshObservation: false,
                     toast: "记一下:{title}(第 {n} 次,给 {missing})"),
            ToolSpec(name: "plain", description: "d", parameters: [], needsFreshObservation: false),
        ]

        func execute(_: ToolCall) async throws -> ToolResult { .success("好") }
    }

    @Test("声明了 toast 的工具,调用时浮窗出一句;没声明的不出。打字的那一轮也出:不看念不念")
    func toastShownWhenCalled() async {
        let calls = [
            ToolCall(id: "c1", name: "note_it", arguments: .object(["title": .string("买\n牛奶"), "n": .number(2)])),
            ToolCall(id: "c2", name: "plain"),
        ]
        let model = ControlledModel([AgentCore.AssistantMessage(text: "", calls: calls), ControlledModel.say("好")])
        let panel = Panel()
        let main = MainAgentRunner(model: model, tools: Noting(), status: panel, sessions: AgentSessions(), modelName: "m")
        main.receive(.person(id: "event:1", source: .text, transcript: "记一下"))
        let finished = await TestWaits.value(Task { @MainActor in await main.settle() })
        if finished == nil { main.stop() }
        // 换行并成空格,数字写成字,没给的参数换成空串
        #expect(panel.informed == ["记一下:买 牛奶(第 2 次,给 )"])
    }
}

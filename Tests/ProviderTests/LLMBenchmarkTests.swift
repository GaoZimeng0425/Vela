import AgentCore
import Testing
@testable import Provider

/// 工单 10:基准判分纯逻辑。
@Suite("LLM 基准判分", .timeLimit(.minutes(1)))
struct LLMBenchmarkTests {
    private func reply(text: String = "", calls: [ToolCall] = []) -> AssistantMessage {
        AssistantMessage(text: text, calls: calls)
    }

    @Test("工具期望:名字与参数子串都命中才算对(大小写不敏感)")
    func toolHit() {
        let call = ToolCall(id: "c", name: "click", arguments: .object(["ref": JSONValue.string("e1")]))
        #expect(LLMBenchmark.judge(.tool(name: "click", argContains: ["ref": "E1"]), reply: reply(calls: [call])))
    }

    @Test("工具期望:名字错/参数缺/参数不含子串/没调用 → 不对")
    func toolMiss() {
        let call = ToolCall(id: "c", name: "type_text", arguments: .object(["text": .string("hello")]))
        #expect(!LLMBenchmark.judge(.tool(name: "click", argContains: [:]), reply: reply(calls: [call])))
        #expect(!LLMBenchmark.judge(.tool(name: "type_text", argContains: ["text": "world"]), reply: reply(calls: [call])))
        #expect(!LLMBenchmark.judge(.tool(name: "type_text", argContains: ["ref": "e1"]), reply: reply(calls: [call])))
        #expect(!LLMBenchmark.judge(.tool(name: "type_text", argContains: [:]), reply: reply(text: "不调工具")))
    }

    @Test("对话期望:无调用且有文本才对;含子串要求按需满足")
    func noTool() {
        #expect(LLMBenchmark.judge(.noTool(replyContains: nil), reply: reply(text: "今天晴")))
        #expect(LLMBenchmark.judge(.noTool(replyContains: "晴"), reply: reply(text: "今天晴")))
        #expect(!LLMBenchmark.judge(.noTool(replyContains: nil), reply: reply(text: "")))
        #expect(!LLMBenchmark.judge(.noTool(replyContains: nil), reply: reply(calls: [
            ToolCall(id: "c", name: "open_app", arguments: .object([:]))
        ])))
    }

    @Test("场景集:五个场景齐备、期望形状合法")
    func scenariosShape() {
        #expect(LLMBenchmark.scenarios.count == 5)
        #expect(LLMBenchmark.scenarios.map(\.id) == ["click-ref", "type-text", "open-app", "press-enter", "chat-only"])
        for s in LLMBenchmark.scenarios {
            if case .tool(let name, _) = s.expected, name.isEmpty {
                Issue.record("空工具名不该出现: \(s.id)")
            }
        }
    }
}

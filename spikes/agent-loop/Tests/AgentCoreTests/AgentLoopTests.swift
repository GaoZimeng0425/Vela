import Foundation
import Testing
@testable import AgentCore

// MARK: - 测试工具

actor EchoTool: AgentTool {
    let schema = ToolSchema(
        name: "echo",
        description: "回声",
        parametersJSON: #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#
    )
    private(set) var receivedArguments: [String] = []

    func execute(argumentsJSON: String) async throws -> ToolResult {
        receivedArguments.append(argumentsJSON)
        return ToolResult(output: "echo: \(argumentsJSON)")
    }
}

final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LoopEvent] = []
    func add(_ event: LoopEvent) {
        lock.lock(); events.append(event); lock.unlock()
    }
    var all: [LoopEvent] {
        lock.lock(); defer { lock.unlock() }
        return events
    }
}

// MARK: - AgentLoop

@Suite struct AgentLoopTests {

    @Test func toolRoundtripExecutesToolAndFeedsResultBack() async throws {
        let echo = EchoTool()
        let mock = MockClient(script: [
            [
                .textDelta("调用工具。"),
                .toolCallStart(id: "t1", name: "echo"),
                .toolCallDelta(id: "t1", jsonFragment: #"{"text":"#),
                .toolCallDelta(id: "t1", jsonFragment: #""你好"}"#),
                .messageDone(stopReason: .toolUse, usage: nil),
            ],
            [
                .textDelta("完成:你说了你好"),
                .messageDone(stopReason: .endTurn, usage: nil),
            ],
        ])
        let loop = AgentLoop(client: mock, registry: ToolRegistry([echo]), model: "test")

        let final = try await loop.run(userInput: "测试")

        #expect(final == "完成:你说了你好")
        let received = await echo.receivedArguments
        #expect(received == [#"{"text":"你好"}"#])

        // 历史应包含: user → assistant(text+toolCall) → user(toolResult) → assistant(text)
        let messages = await loop.messages
        #expect(messages.count == 4)
        guard case .toolResult(let id, let name, let content, let isError) = messages[2].blocks[0] else {
            Issue.record("第三条消息应是 toolResult"); return
        }
        #expect(id == "t1")
        #expect(name == "echo")
        #expect(content.contains("你好"))
        #expect(!isError)
    }

    @Test func unknownToolReportsErrorAndContinues() async throws {
        let mock = MockClient(script: [
            [
                .toolCallStart(id: "t1", name: "不存在的工具"),
                .toolCallDelta(id: "t1", jsonFragment: "{}"),
                .messageDone(stopReason: .toolUse, usage: nil),
            ],
            [
                .textDelta("工具不存在,我直接回答。"),
                .messageDone(stopReason: .endTurn, usage: nil),
            ],
        ])
        let loop = AgentLoop(client: mock, registry: ToolRegistry([]), model: "test")

        let final = try await loop.run(userInput: "测试")

        #expect(final == "工具不存在,我直接回答。")
        let messages = await loop.messages
        guard case .toolResult(_, _, let content, let isError) = messages[2].blocks[0] else {
            Issue.record("应有错误 toolResult"); return
        }
        #expect(isError)
        #expect(content.contains("unknown tool"))
    }

    @Test func roundLimitStopsLoop() async throws {
        // 剧本每次都回放同一轮(永远要工具),maxRounds=3 时应停
        let alwaysTool: [StreamEvent] = [
            .toolCallStart(id: "t", name: "echo"),
            .toolCallDelta(id: "t", jsonFragment: "{}"),
            .messageDone(stopReason: .toolUse, usage: nil),
        ]
        let mock = MockClient(script: [alwaysTool])
        let loop = AgentLoop(client: mock, registry: ToolRegistry([EchoTool()]), model: "test", maxRounds: 3)

        let collector = EventCollector()
        _ = try await loop.run(userInput: "x") { collector.add($0) }

        guard case .finished(_, let rounds, let stoppedByRoundLimit) = collector.all.last! else {
            Issue.record("应有 finished 事件"); return
        }
        #expect(rounds == 3)
        #expect(stoppedByRoundLimit)
    }
}

// MARK: - 适配器请求体

@Suite struct RequestBodyTests {

    @Test func anthropicBodyShape() async throws {
        let request = LLMRequest(
            model: "m",
            system: "你是助手",
            messages: [
                .user("你好"),
                Message(role: .assistant, blocks: [.toolCall(id: "t1", name: "now", argumentsJSON: #"{"format":"iso"}"#)]),
                Message(role: .user, blocks: [.toolResult(id: "t1", name: "now", content: "2026", isError: false)]),
                Message(role: .user, blocks: [.text("继续")]),  // 连续 user 应被合并
            ],
            tools: [ToolSchema(name: "now", description: "时间", parametersJSON: #"{"type":"object"}"#)]
        )
        let data = try AnthropicClient.requestBody(request)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(obj["system"] as? String == "你是助手")
        #expect(obj["stream"] as? Bool == true)

        let messages = try #require(obj["messages"] as? [[String: Any]])
        // user("你好") / assistant(tool_use) / user([tool_result + "继续"] 连续合并) → 共 3 条
        #expect(messages.count == 3)

        let merged = messages[2]
        let blocks = try #require(merged["content"] as? [[String: Any]])
        #expect(blocks.count == 2)  // tool_result + 后续 text 合并进同一条 user 消息
        #expect(blocks[0]["tool_use_id"] as? String == "t1")

        let assistantMessage = messages[1]
        #expect(assistantMessage["role"] as? String == "assistant")
        let assistantBlocks = try #require(assistantMessage["content"] as? [[String: Any]])
        #expect(assistantBlocks[0]["type"] as? String == "tool_use")
        let input = try #require(assistantBlocks[0]["input"] as? [String: Any])
        #expect(input["format"] as? String == "iso")

        let tools = try #require(obj["tools"] as? [[String: Any]])
        #expect(tools[0]["input_schema"] != nil)
    }

    @Test func openAIBodyShape() async throws {
        let request = LLMRequest(
            model: "m",
            messages: [
                .user("你好"),
                Message(role: .assistant, blocks: [.toolCall(id: "t1", name: "now", argumentsJSON: "{}")]),
                Message(role: .user, blocks: [.toolResult(id: "t1", name: "now", content: "2026", isError: false)]),
            ],
            tools: [ToolSchema(name: "now", description: "时间", parametersJSON: #"{"type":"object"}"#)]
        )
        let data = try OpenAICompatibleClient.requestBody(request)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(obj["stream"] as? Bool == true)

        let messages = try #require(obj["messages"] as? [[String: Any]])
        // user / assistant(tool_calls) / tool 三条分开
        #expect(messages.count == 3)
        #expect(messages[0]["role"] as? String == "user")

        let assistant = messages[1]
        let toolCalls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(toolCalls[0]["id"] as? String == "t1")
        let fn = try #require(toolCalls[0]["function"] as? [String: Any])
        #expect(fn["name"] as? String == "now")

        let toolMessage = messages[2]
        #expect(toolMessage["role"] as? String == "tool")
        #expect(toolMessage["tool_call_id"] as? String == "t1")

        let tools = try #require(obj["tools"] as? [[String: Any]])
        let tfn = try #require(tools[0]["function"] as? [String: Any])
        #expect(tfn["parameters"] != nil)
    }
}

import AgentCore
import Foundation
import Testing
@testable import Provider

/// Anthropic Messages 格式(ADR-0026 第 23 节):中立会话 → 请求正文、流 → 回复
@Suite("MessagesWire")
struct MessagesWireTests {
    private static func client(_ lines: [String] = []) -> OpenAICompatibleClient {
        var config = OpenAICompatibleClient.Config(apiKey: "k", baseURL: URL(string: "https://open.bigmodel.cn/api/coding/paas/v4/chat/completions")!)
        config.messagesURL = URL(string: "https://open.bigmodel.cn/api/anthropic/v1/messages")
        config.carryReasoning = true
        return OpenAICompatibleClient(config: config) { _ in
            (AsyncThrowingStream { continuation in
                lines.forEach { continuation.yield("data: " + $0) }
                continuation.finish()
            }, HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func sent(tools: [ToolSpec]) throws -> (request: URLRequest, body: [String: Any]) {
        let loaded = ToolResult.success("已加载,下一步可以直接调用:calendar_events、mcp__pulse__clean")
        let request = try Self.client().buildRequest(ModelRequest(system: "s", items: [
            .user("明天有什么"),
            .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "a", name: "find_tools", args: ["names": "x"]),
                                                          ToolCall(id: "b", name: "look", args: ["q": "屏"])], reasoning: "先加载")),
            .toolResult(callID: "a", name: "find_tools", result: loaded),
            .toolResult(callID: "b", name: "look", result: .success("桌面")),
        ], tools: tools, runtimeContext: "现在 12:00", sessionID: "s-1"))
        return (request, try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
    }

    @Test("加载工具的结果写成工具引用,只引用这次清单里有的;同一条回复的结果并在一条里")
    func references() throws {
        let calendar = ToolSpec(name: "calendar_events", description: "查日程", parameters: [], deferred: true)
        let (request, body) = try sent(tools: [ToolLoading.spec, calendar])
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") != nil)
        #expect(request.value(forHTTPHeaderField: "x-session-id") == "s-1")
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools.map { $0["defer_loading"] as? Bool } == [nil, true])
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user", "system"])
        let reply = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(reply.map { $0["type"] as? String } == ["thinking", "tool_use", "tool_use"])
        #expect((reply[2]["input"] as? [String: String]) == ["q": "屏"])
        let results = try #require(messages[2]["content"] as? [[String: Any]])
        #expect((results[0]["content"] as? [[String: String]]) == [["type": "tool_reference", "tool_name": "calendar_events"]])
        #expect((results[1]["content"] as? String)?.contains("桌面") == true)
    }

    @Test("只有带着加载工具的请求走这个格式;干活 Agent、收尾一问这些照旧走 chat/completions")
    func onlyWhenLoading() throws {
        #expect(try sent(tools: [ToolLoading.spec]).request.url?.path == "/api/anthropic/v1/messages")
        for tools in [[], [ToolSpec(name: "look", description: "看", parameters: [])]] {
            let (request, body) = try sent(tools: tools)
            #expect(request.url?.path == "/api/coding/paas/v4/chat/completions")
            #expect(body["system"] == nil)
        }
    }

    @Test("加载过的工具一个都不在了(MCP 断开):不写引用,否则接口拒收整个请求")
    func droppedTools() throws {
        let messages = try #require(try sent(tools: [ToolLoading.spec]).body["messages"] as? [[String: Any]])
        let results = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(results[0]["content"] is String)
    }

    @Test("流:文字直通,参数分片接起来,思考留着;输入把命中缓存的加回来")
    func stream() async throws {
        var deltas = ""
        var usage: TokenUsage?
        var finish: ModelFinishReason?
        var reply: AssistantMessage?
        for try await event in Self.client([
            #"{"type":"message_start","message":{"usage":{"input_tokens":0,"output_tokens":0}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"想"}}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"我查"}}"#,
            #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"t1","name":"calendar_events","input":{}}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"day\":"}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"2027-01-03\"}"}}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"input_tokens":78,"cache_read_input_tokens":10304,"output_tokens":9}}"#,
            #"{"type":"message_stop"}"#,
        ]).stream(ModelRequest(system: "s", items: [.user("x")], tools: [ToolLoading.spec])) {
            switch event {
            case .textDelta(let text): deltas += text
            case .usage(let reported): usage = reported
            case .finished(let reason): finish = reason
            case .done(let message): reply = message
            }
        }
        #expect(deltas == "我查")
        #expect(finish == .toolCalls)
        #expect(reply == AssistantMessage(text: "我查", calls: [ToolCall(id: "t1", name: "calendar_events", args: ["day": "2027-01-03"])], reasoning: "想"))
        #expect(usage?.input == 10382)
        #expect(usage?.cachedInput == 10304)
    }

    @Test("错误码写在文字开头的方括号里也认得:额度用完不当限流重试,超长照样触发压缩")
    func businessCodes() {
        func body(_ message: String) -> String { #"{"type":"error","error":{"type":"rate_limit_error","message":"\#(message)"}}"# }
        #expect(ModelError.http(429, body("[1308][已达到 5 小时的使用上限][20261015]")).modelFailure.kind == .quota)
        #expect(ModelError.http(429, body("[1302][您的账户已达到速率限制][20260605]")).modelFailure.kind == .rateLimited)
        #expect(ContextOverflowMatcher.matches(status: 400, body: body("[1261][too long][2026]")))
        #expect(ContextOverflowMatcher.matches(body: "[1261][too long][2026]"))
    }

    @Test("没有文字也没有调用的回复不发,只有图的话不带空文字")
    func emptyContent() {
        let request = ModelRequest(system: "s", items: [
            .observation(Observation(text: "", imageJPEG: Data([1]))), .assistant(AssistantMessage(text: "", reasoning: "想")), .user("在吗"),
        ])
        let messages = MessagesWire.messages(request, carryReasoning: true)
        #expect(messages.map { $0["role"] as? String } == ["user", "user"])
        #expect((messages[0]["content"] as? [[String: Any]])?.count == 1)
    }

    @Test("只有编程套餐地址加它的几个模型走这个格式", arguments: [
        ("https://open.bigmodel.cn/api/coding/paas/v4", "glm-5.4", true), ("https://open.bigmodel.cn/api/coding/paas/v4", "glm-5v-turbo", false),
        ("https://open.bigmodel.cn/api/paas/v4", "glm-5.4", false), ("https://api.deepseek.com/v1", "glm-5.4", false),
    ])
    func route(address: String, model: String, messages: Bool) throws {
        #expect((try ModelEndpoint.parse(address).get().messagesURL(model: model) != nil) == messages)
    }
}

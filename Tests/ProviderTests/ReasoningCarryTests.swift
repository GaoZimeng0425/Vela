import Foundation
import Testing
import AgentCore
@testable import Provider

/// 思考回传(ADR-0026 第 5 节):开关默认关,关着时与从前逐字相同;开着时流里的 reasoning_content 原样存进回复,
/// 下次请求在这条回复上原样带回
@Suite("思考回传")
struct ReasoningCarryTests {
    private static let lines = [
        #"data: {"choices":[{"index":0,"delta":{"reasoning_content":"先想"},"finish_reason":null}]}"#,
        #"data: {"choices":[{"index":0,"delta":{"reasoning_content":"一想"},"finish_reason":null}]}"#,
        #"data: {"choices":[{"index":0,"delta":{"content":"好"},"finish_reason":"stop"}]}"#,
        "data: [DONE]",
    ]

    private static func client(carry: Bool, clearThinking: Bool = false) -> OpenAICompatibleClient {
        var config = OpenAICompatibleClient.Config(apiKey: "k")
        config.carryReasoning = carry
        config.clearThinking = clearThinking
        return OpenAICompatibleClient(config: config) { _ in
            let stream = AsyncThrowingStream<String, Error> { continuation in
                for line in Self.lines { continuation.yield(line) }
                continuation.finish()
            }
            return (stream, HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func reply(from client: OpenAICompatibleClient) async throws -> AssistantMessage {
        for try await event in client.stream(ModelRequest(system: "s", items: [.user("x")])) {
            if case .done(let message) = event { return message }
        }
        throw ModelError.emptyReply
    }

    private static func messages(_ body: [String: Any]) -> [[String: Any]] {
        body["messages"] as! [[String: Any]]
    }

    @Test("开关默认关:回复里不留思考,与从前逐字相同")
    func offByDefault() async throws {
        #expect(try await Self.reply(from: Self.client(carry: false)) == AssistantMessage(text: "好"))
    }

    @Test("开关开着:流里的 reasoning_content 分片按先后接起来,原样存进回复")
    func carriedVerbatim() async throws {
        #expect(try await Self.reply(from: Self.client(carry: true)) == AssistantMessage(text: "好", reasoning: "先想一想"))
    }

    @Test("发请求:带思考的回复原样带回 reasoning_content;没有的不带这个键")
    func sentBackVerbatim() throws {
        let with = AssistantMessage(text: "好", calls: [ToolCall(id: "c1", name: "open_app", args: ["name": "备忘录"])], reasoning: "先想一想")
        let request = ModelRequest(system: "s", items: [.user("x"), .assistant(with), .assistant(AssistantMessage(text: "好"))])
        let body = try JSONSerialization.jsonObject(with: Self.client(carry: true).buildRequest(request).httpBody!) as! [String: Any]
        let sent = Self.messages(body)
        #expect(sent.count == 4)
        #expect(sent[2]["reasoning_content"] as? String == "先想一想")
        #expect(sent[2]["tool_calls"] != nil)
        #expect(sent[3]["reasoning_content"] == nil)
    }

    @Test("开关关着:账上留着思考的记录(开着时记下的)也不发回去")
    func offDoesNotSend() throws {
        let kept = AssistantMessage(text: "好", reasoning: "先想一想")
        let request = ModelRequest(system: "s", items: [.user("x"), .assistant(kept), .user("再来")])
        let body = try JSONSerialization.jsonObject(with: Self.client(carry: false).buildRequest(request).httpBody!) as! [String: Any]
        #expect(Self.messages(body)[2]["reasoning_content"] == nil)
    }

    @Test("保留式思考:开了请求里才带 thinking.clear_thinking = false")
    func preservedThinkingFlag() throws {
        let request = ModelRequest(system: "s", items: [.user("x")])
        let off = try JSONSerialization.jsonObject(with: Self.client(carry: true).buildRequest(request).httpBody!) as! [String: Any]
        let on = try JSONSerialization.jsonObject(with: Self.client(carry: true, clearThinking: true).buildRequest(request).httpBody!) as! [String: Any]
        #expect(off["thinking"] == nil)
        #expect((on["thinking"] as? [String: Any])?["clear_thinking"] as? Bool == false)
    }
}

import AgentCore
import Foundation
import Testing
@testable import Provider

/// 上下文超长的识别:按状态码 + 错误码 / 文案,认出来抛 `ContextWindowExceeded`,其余照旧。
@Suite("上下文超长识别", .timeLimit(.minutes(5)))
struct ContextOverflowTests {
    @Test("智谱错误码 1261、OpenAI context_length_exceeded(字符串或数字码)都认")
    func codes() {
        #expect(ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"code":"1261","message":"Prompt 超长"}}"#))
        #expect(ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"code":1261,"message":"x"}}"#))
        #expect(ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"code":"context_length_exceeded","message":"x"}}"#))
    }

    @Test("只有文案的端点按常见措辞认(大小写不敏感)")
    func phrases() {
        #expect(ContextOverflowMatcher.matches(status: 400, body: "This model's Maximum Context Length is 128000 tokens"))
        #expect(ContextOverflowMatcher.matches(status: 413, body: "prompt is too long"))
        #expect(ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"message":"输入超过最大长度"}}"#))
        #expect(ContextOverflowMatcher.matches(body: "上下文长度超出限制"))
    }

    @Test("5xx、429、2xx 与别的 4xx 不算;别的字段「超长」不算")
    func notOverflow() {
        #expect(!ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"code":"1214","message":"文件名超长"}}"#))
        #expect(ContextOverflowMatcher.matches(status: 400, body: "输入超长"))
        #expect(ContextOverflowMatcher.matches(status: 400, body: "上下文超长"))
        #expect(!ContextOverflowMatcher.matches(status: 500, body: "context length"))
        #expect(!ContextOverflowMatcher.matches(status: 429, body: "context length"))
        #expect(!ContextOverflowMatcher.matches(status: 200, body: "context length"))
        #expect(!ContextOverflowMatcher.matches(status: 400, body: #"{"error":{"code":"1210","message":"参数错误"}}"#))
        #expect(!ContextOverflowMatcher.matches(status: 401, body: "invalid api key"))
    }

    private static func client(status: Int, body: [String]) -> OpenAICompatibleClient {
        OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            let lines = AsyncThrowingStream<String, Error> { continuation in
                for line in body { continuation.yield(line) }
                continuation.finish()
            }
            return (lines, HTTPURLResponse(url: URL(string: "https://x")!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func collect(_ client: OpenAICompatibleClient) async throws {
        for try await _ in client.stream(ModelRequest(system: "s", items: [.user("x")])) {}
    }

    @Test("客户端:HTTP 400 + 超长错误体 → ContextWindowExceeded(带原话);别的 400 照旧 ModelError.http")
    func clientThrows() async {
        let body = #"{"error":{"code":"1261","message":"Prompt 超长"}}"#
        await #expect(throws: ContextWindowExceeded(detail: body)) {
            try await Self.collect(Self.client(status: 400, body: [body]))
        }
        await #expect(throws: ModelError.http(400, "bad")) {
            try await Self.collect(Self.client(status: 400, body: ["bad"]))
        }
    }

    @Test("客户端:流里端点报超长 → ContextWindowExceeded")
    func streamEndpointError() async {
        let line = #"data: {"error":{"code":"1261","message":"Prompt 超长"}}"#
        await #expect(throws: ContextWindowExceeded.self) {
            try await Self.collect(Self.client(status: 200, body: [line, "data: [DONE]"]))
        }
    }

    @Test("客户端:结束原因写着超出上下文窗口(智谱文档列的结束原因之一) → ContextWindowExceeded")
    func finishReasonOverflow() async {
        let line = #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"model_context_window_exceeded"}]}"#
        await #expect(throws: ContextWindowExceeded.self) {
            try await Self.collect(Self.client(status: 200, body: [line, "data: [DONE]"]))
        }
    }

    @Test("客户端:已推出文字后结束原因才是超出上下文窗口 → 不认作超长(重发会让流式文字重复),文字照常交付")
    func finishReasonOverflowAfterText() async throws {
        let text = #"data: {"choices":[{"index":0,"delta":{"content":"好"},"finish_reason":"model_context_window_exceeded"}]}"#
        var shown = ""
        for try await event in Self.client(status: 200, body: [text, "data: [DONE]"]).stream(ModelRequest(system: "s", items: [.user("x")])) {
            if case .textDelta(let piece) = event { shown += piece }
        }
        #expect(shown == "好")
    }

    @Test("客户端:流里已推出文字后才报超长 → 不认作超长(重发会让流式文字重复),照旧按端点报错")
    func streamOverflowAfterText() async {
        let text = #"data: {"choices":[{"index":0,"delta":{"content":"好"}}]}"#
        let error = #"data: {"error":{"code":"1261","message":"Prompt 超长"}}"#
        await #expect(throws: ModelError.badResponse("端点报错:Prompt 超长")) {
            try await Self.collect(Self.client(status: 200, body: [text, error, "data: [DONE]"]))
        }
    }

    @Test("给人看的说明:截短、压平换行")
    func description() {
        let error = ContextWindowExceeded(detail: "第一行\n" + String(repeating: "长", count: 300))
        #expect(error.localizedDescription.hasPrefix("上下文超长:第一行 "))
        #expect(error.localizedDescription.count <= "上下文超长:".count + 120)
    }
}

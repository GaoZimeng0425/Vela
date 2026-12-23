import Foundation
import Testing
import AgentCore
@testable import Provider

@Suite("带服务器文字的错误里不留 key")
struct ErrorScrubbingTests {
    private static let key = "sk-test/0123456789abcdef"

    private func failure(status: Int, lines: [String]) async -> (any Error)? {
        let client = OpenAICompatibleClient(config: .init(apiKey: Self.key)) { _ in
            let stream = AsyncThrowingStream<String, Error> { continuation in
                lines.forEach { continuation.yield($0) }
                continuation.finish()
            }
            let response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: status,
                                           httpVersion: nil, headerFields: nil)!
            return (stream, response)
        }
        do {
            _ = try await client.complete(ModelRequest(system: "s", items: [.user("hi")]))
            return nil
        } catch {
            return error
        }
    }

    private func expectClean(_ error: (any Error)?) {
        let text = String(describing: error)
        #expect(!text.contains("0123456789abcdef"))
        #expect(text.contains("〔API key〕"))
    }

    @Test("HTTP 正文(含 JSON 把斜杠转义过的写法)")
    func httpBody() async {
        let escaped = Self.key.replacingOccurrences(of: "/", with: "\\/")
        expectClean(await failure(status: 401, lines: ["bad key \(Self.key) / \(escaped)"]))
    }

    @Test("流内 error")
    func streamError() async {
        expectClean(await failure(status: 200, lines: ["data: {\"error\":{\"message\":\"bad \(Self.key)\"}}", "data: [DONE]"]))
    }

    @Test("上下文超长的 detail,分类照旧认得出")
    func overflow() async {
        let body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"context_length_exceeded \(Self.key)\"}}"
        for (status, lines) in [(400, [body]), (200, ["data: \(body)"])] {
            let error = await failure(status: status, lines: lines)
            #expect(error is ContextWindowExceeded)
            expectClean(error)
        }
    }

    @Test("欠费一类照旧认得出")
    func quota() async {
        let error = await failure(status: 429, lines: ["{\"error\":{\"code\":\"1113\",\"message\":\"\(Self.key)\"}}"])
        #expect((error as? ModelError)?.modelFailure.kind == .quota)
        expectClean(error)
    }
}

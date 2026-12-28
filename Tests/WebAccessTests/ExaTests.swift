import Foundation
import Testing
@testable import WebAccess

@Suite("Exa 适配器")
struct ExaTests {
    private func provider(_ transport: FakeTransport) throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.exa.provider(key: "exa-test", address: nil, transport: transport))
    }

    @Test("没有 key 就没有 provider")
    func needsKey() {
        #expect(WebService.exa.provider(key: nil, address: nil, transport: FakeTransport("")) == nil)
        #expect(WebService.exa.provider(key: "", address: nil, transport: FakeTransport("")) == nil)
    }

    @Test("搜索:x-api-key 头、正文与高亮摘要")
    func search() async throws {
        let transport = FakeTransport(
            #"{"results":[{"title":"甲","url":"https://a.com","publishedDate":"2026-01-02","highlights":["x","y"]}]}"#)
        let hits = try await provider(transport).search("q")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.exa.ai/search")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "exa-test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.bodyJSON["query"] as? String == "q")
        #expect(request.bodyJSON["type"] as? String == "auto")
        #expect(request.bodyJSON["numResults"] as? Int == 10)
        #expect((request.bodyJSON["contents"] as? [String: Any])?["highlights"] as? Bool == true)
        #expect(hits.first?.date == "2026-01-02")
        #expect(hits.first?.summary == "x\ny")
    }

    @Test("读网页:/contents;200 里也可能全是失败")
    func contents() async throws {
        let transport = FakeTransport(#"{"results":[{"title":"甲","url":"https://a.com","text":"正文"}],"statuses":[]}"#)
        #expect(try await provider(transport).fetch("https://a.com") == WebPage(title: "甲", text: "正文"))
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.exa.ai/contents")
        #expect(request.bodyJSON["urls"] as? [String] == ["https://a.com"])
        #expect((request.bodyJSON["text"] as? [String: Any])?["linkStyle"] as? String == "full")
        let failing = try provider(FakeTransport(
            #"{"results":[],"statuses":[{"id":"u","status":"error","error":{"tag":"CRAWL_NOT_FOUND","httpStatusCode":404}}]}"#))
        #expect(await failureKind { try await failing.fetch("https://a.com") } == .unreadable("CRAWL_NOT_FOUND 404"))
    }

    @Test("401、402 与空结果、坏返回")
    func failures() async throws {
        let unauthorized = try provider(FakeTransport(status: 401, #"{"error":"Invalid API key","tag":"INVALID_API_KEY"}"#))
        #expect(await failureKind { try await unauthorized.search("a") } == .badKey(401))
        let spent = try provider(FakeTransport(status: 402, "{}"))
        #expect(await failureKind { try await spent.search("a") } == .quota(402))
        #expect(try await provider(FakeTransport(#"{"results":[]}"#)).search("a").isEmpty)
        let garbage = try provider(FakeTransport("[]"))
        #expect(await failureKind { try await garbage.search("a") } == .badResponse)
    }
}

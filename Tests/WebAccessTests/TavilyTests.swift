import Foundation
import Testing
@testable import WebAccess

@Suite("Tavily 适配器")
struct TavilyTests {
    private func provider(_ transport: FakeTransport) throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.tavily.provider(key: "tvly-test", address: nil, transport: transport))
    }

    @Test("搜索的地址、头、正文与结果")
    func search() async throws {
        let transport = FakeTransport(
            #"{"results":[{"title":"甲","url":"https://a.com","content":"摘要","published_date":"2026-01-02"}]}"#)
        let hits = try await provider(transport).search("q")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.tavily.com/search")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tvly-test")
        #expect(request.bodyJSON["query"] as? String == "q")
        #expect(request.bodyJSON["max_results"] as? Int == 10)
        #expect(hits == [WebSearchHit(title: "甲", url: "https://a.com", date: "2026-01-02", summary: "摘要")])
    }

    @Test("读网页:/extract;失败在 failed_results")
    func extract() async throws {
        let transport = FakeTransport(#"{"results":[{"url":"https://a.com","raw_content":"正文"}],"failed_results":[]}"#)
        #expect(try await provider(transport).fetch("https://a.com") == WebPage(title: nil, text: "正文"))
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.tavily.com/extract")
        #expect(request.bodyJSON["urls"] as? [String] == ["https://a.com"])
        #expect(request.bodyJSON["format"] as? String == "markdown")
        let failing = try provider(FakeTransport(#"{"results":[],"failed_results":[{"url":"u","error":"blocked"}]}"#))
        #expect(await failureKind { try await failing.fetch("https://a.com") } == .unreadable("blocked"))
    }

    @Test("401、套餐用完(432)、空结果、坏返回")
    func failures() async throws {
        let unauthorized = try provider(FakeTransport(status: 401, #"{"detail":{"error":"Unauthorized"}}"#))
        #expect(await failureKind { try await unauthorized.search("a") } == .badKey(401))
        let spent = try provider(FakeTransport(status: 432, "{}"))
        #expect(await failureKind { try await spent.search("a") } == .quota(432))
        let bad = try provider(FakeTransport(status: 400, #"{"detail":{"error":"query too long"}}"#))
        #expect(await failureKind { try await bad.search("a") } == .rejected(400, "query too long"))
        #expect(try await provider(FakeTransport(#"{"results":[]}"#)).search("a").isEmpty)
        let garbage = try provider(FakeTransport("nope"))
        #expect(await failureKind { try await garbage.search("a") } == .badResponse)
    }
}

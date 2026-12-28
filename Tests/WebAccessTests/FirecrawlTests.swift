import Foundation
import Testing
@testable import WebAccess

@Suite("Firecrawl 适配器")
struct FirecrawlTests {
    private func provider(_ transport: FakeTransport, key: String? = nil) throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.firecrawl.provider(key: key, address: nil, transport: transport))
    }

    @Test("搜索的地址、正文与结果;没填 key 不带 Authorization")
    func search() async throws {
        let transport = FakeTransport(#"{"success":true,"data":{"web":[{"url":"https://a.com","title":"甲","description":"说明"}]}}"#)
        let hits = try await provider(transport).search("swift")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.firecrawl.dev/v2/search")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.bodyJSON["query"] as? String == "swift")
        #expect(request.bodyJSON["limit"] as? Int == 10)
        #expect(hits == [WebSearchHit(title: "甲", url: "https://a.com", date: nil, summary: "说明")])
    }

    @Test("读网页的正文与 key;success:false 是这个网页读不到")
    func scrape() async throws {
        let transport = FakeTransport(##"{"success":true,"data":{"markdown":"# 正文","metadata":{"title":"甲"}}}"##)
        let page = try await provider(transport, key: "fc-test").fetch("https://a.com")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.firecrawl.dev/v2/scrape")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fc-test")
        #expect(request.bodyJSON["url"] as? String == "https://a.com")
        #expect(request.bodyJSON["formats"] as? [String] == ["markdown"])
        #expect(request.bodyJSON["onlyMainContent"] as? Bool == true)
        #expect(page == WebPage(title: "甲", text: "# 正文"))
        let failing = try provider(FakeTransport(#"{"success":false,"error":"DNS resolution failed"}"#))
        #expect(await failureKind { try await failing.fetch("https://a.com") } == .unreadable("DNS resolution failed"))
    }

    @Test("401、429 与看不懂的返回;空结果")
    func failures() async throws {
        let unauthorized = try provider(FakeTransport(status: 401, #"{"success":false,"error":"Unauthorized: Invalid token"}"#))
        #expect(await failureKind { try await unauthorized.search("a") } == .badKey(401))
        let limited = try provider(FakeTransport(status: 429, "{}"))
        #expect(await failureKind { try await limited.fetch("https://a.com") } == .quota(429))
        let garbage = try provider(FakeTransport("oops"))
        #expect(await failureKind { try await garbage.search("a") } == .badResponse)
        #expect(try await provider(FakeTransport(#"{"success":true,"data":{}}"#)).search("a").isEmpty)
    }
}

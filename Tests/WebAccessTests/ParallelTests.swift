import Foundation
import Testing
@testable import WebAccess

@Suite("Parallel 适配器")
struct ParallelTests {
    private func provider(_ transport: FakeTransport, key: String? = nil) throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.parallel.provider(key: key, address: nil, transport: transport))
    }

    private static func sse(_ structured: String, isError: Bool = false) -> String {
        "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"isError\":\(isError),\"structuredContent\":\(structured)}}\n\n"
    }

    @Test("搜索:一次 POST 的 JSON-RPC,没填 key 不带 Authorization;结果从 SSE 里读")
    func search() async throws {
        let first = #"{"url":"https://a.com/x","title":"甲","publish_date":"2026-11-02","excerpts":["一段","二段"]}"#
        let second = #"{"url":"https://b.com","title":null,"publish_date":null,"excerpts":[]}"#
        let transport = FakeTransport(Self.sse(#"{"results":[\#(first),\#(second)]}"#))
        let hits = try await provider(transport).search("西湖")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://mcp.parallel.ai/mcp")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json, text/event-stream")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.bodyJSON["method"] as? String == "tools/call")
        let params = try #require(request.bodyJSON["params"] as? [String: Any])
        #expect(params["name"] as? String == "web_search")
        let arguments = try #require(params["arguments"] as? [String: Any])
        #expect(arguments["objective"] as? String == "西湖")
        #expect(arguments["search_queries"] as? [String] == ["西湖"])
        #expect(hits.count == 2)
        #expect(hits[0].title == "甲")
        #expect(hits[0].date == "2026-11-02")
        #expect(hits[0].summary.contains("一段") && hits[0].summary.contains("二段"))
    }

    @Test("带 key 放 Bearer;坏 key 回 401")
    func key() async throws {
        let transport = FakeTransport(status: 401, #"{"code":16,"message":"Invalid API key (C.1)"}"#)
        let provider = try provider(transport, key: "pk-test")
        #expect(await failureKind { try await provider.search("a") } == .badKey(401))
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer pk-test")
    }

    @Test("读网页:full_content;读不到时 200 里带 errors")
    func fetch() async throws {
        let transport = FakeTransport(Self.sse(#"{"results":[{"url":"https://a.com","title":"甲","full_content":"正文"}]}"#))
        let page = try await provider(transport).fetch("https://a.com")
        #expect(page == WebPage(title: "甲", text: "正文"))
        let params = try #require(transport.requests.first?.bodyJSON["params"] as? [String: Any])
        #expect(params["name"] as? String == "web_fetch")
        let arguments = try #require(params["arguments"] as? [String: Any])
        #expect(arguments["urls"] as? [String] == ["https://a.com"])
        #expect(arguments["full_content"] as? Bool == true)

        let failing = FakeTransport(Self.sse(#"{"results":[],"errors":[{"url":"u","error_type":"connect_error","http_status_code":null}]}"#))
        let bad = try self.provider(failing)
        #expect(await failureKind { try await bad.fetch("https://a.com") } == .unreadable("connect_error"))
    }

    @Test("没有 full_content 就拼 excerpts;空结果与看不懂的返回")
    func edges() async throws {
        let excerpts = FakeTransport(Self.sse(#"{"results":[{"url":"u","excerpts":["甲","乙"]}]}"#))
        #expect(try await provider(excerpts).fetch("https://a.com").text == "甲\n\n乙")
        #expect(try await provider(FakeTransport(Self.sse(#"{"results":[]}"#))).search("a").isEmpty)
        let garbage = try provider(FakeTransport("<html>"))
        #expect(await failureKind { try await garbage.search("a") } == .badResponse)
        let toolError = try provider(FakeTransport(
            #"data: {"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"boom"}]}}"#))
        #expect(await failureKind { try await toolError.search("a") } == .rejected(200, "boom"))
    }
}

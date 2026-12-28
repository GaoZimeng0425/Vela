import Foundation
import Testing
@testable import WebAccess

@Suite("五家联网服务的适配器")
struct WebProviderTests {
    /// 假服务:回固定内容,把收到的请求交给 `check`
    private func provider(_ service: WebService, _ reply: String, status: Int = 200,
                          check: @escaping @Sendable (URLRequest) -> Void = { _ in }) throws -> any WebProvider {
        let provider = service.provider(key: "k", address: WebService.rustxngAddress) { request in
            check(request)
            let url = try #require(request.url)
            return (Data(reply.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        return try #require(provider)
    }

    @Test("搜索:各家的字段都落成同一种结果", arguments: [
        (WebService.parallel, "data: {\"result\":{\"structuredContent\":{\"results\":[{\"url\":\"https://a.com\",\"title\":\"T\",\"publish_date\":\"D\",\"excerpts\":[\"S\"]}]}}}\r\n\r\n"),
        (.exa, #"{"results":[{"url":"https://a.com","title":"T","publishedDate":"D","highlights":["S"]}]}"#),
        (.tavily, #"{"results":[{"url":"https://a.com","title":"T","published_date":"D","content":"S"}]}"#),
        (.rustxng, #"{"results":[{"url":"https://a.com","title":"T","publishedDate":"D","content":"S"},{"title":"没有网址"}]}"#),
    ])
    func search(service: WebService, reply: String) async throws {
        #expect(try await provider(service, reply).search("q") == [WebHit(title: "T", url: "https://a.com", date: "D", summary: "S")])
    }

    @Test("Firecrawl 的搜索没有日期,标题可能是数组")
    func firecrawl() async throws {
        let found = try await provider(.firecrawl, #"{"success":true,"data":{"web":[{"url":"https://a.com","title":"T","description":"S"}]}}"#).search("q")
        #expect(found == [WebHit(title: "T", url: "https://a.com", date: nil, summary: "S")])
        let page = try await provider(.firecrawl, #"{"success":true,"data":{"markdown":"M","metadata":{"title":["T","U"],"statusCode":200}}}"#).fetch("https://a.com")
        #expect(page == WebPage(title: "T", text: "M"))
    }

    @Test("读网页", arguments: [
        (WebService.parallel, #"{"result":{"content":[{"text":"{\"results\":[{\"title\":\"T\",\"full_content\":\"M\"}]}"}]}}"#),
        (.exa, #"{"results":[{"title":"T","text":"M"}]}"#),
        (.tavily, #"{"results":[{"raw_content":"M"}]}"#),
        (.rustxng, #"{"status":"ok","title":"T","markdown":"M"}"#),
    ])
    func fetch(service: WebService, reply: String) async throws {
        let page = try await provider(service, reply).fetch("https://a.com")
        #expect(page == WebPage(title: service == .tavily ? nil : "T", text: "M"))
    }

    @Test("失败写明哪家、什么原因", arguments: [
        (WebService.parallel, 200, #"{"result":{"isError":true,"content":[{"text":"why"}]}}"#),
        (.parallel, 200, #"{"result":{"structuredContent":{"results":[],"errors":[{"error_type":"why"}]}}}"#),
        (.firecrawl, 200, #"{"success":false,"error":"why"}"#),
        (.firecrawl, 200, #"{"success":true,"data":{"markdown":"错误页","metadata":{"statusCode":404,"error":"why"}}}"#),
        (.exa, 200, #"{"results":[],"statuses":[{"error":{"tag":"why"}}]}"#),
        (.tavily, 200, #"{"results":[],"failed_results":[{"error":"why"}]}"#),
        (.tavily, 401, "why"),
        (.rustxng, 502, #"{"status":"error","error":"why"}"#),
    ])
    func failures(service: WebService, status: Int, reply: String) async throws {
        let error = await #expect(throws: WebFailure.self) { try await provider(service, reply, status: status).fetch("https://a.com") }
        let text = error?.localizedDescription ?? ""
        #expect(text.hasPrefix(service.name) && (text.contains("why") || text.contains("404")))
    }

    @Test("key 各放各的位置;RustXNG 的加号要编码;Exa、Tavily 没 key 用不了")
    func requests() async throws {
        _ = try await provider(.exa, #"{"results":[]}"#) { #expect($0.value(forHTTPHeaderField: "x-api-key") == "k") }.search("q")
        _ = try await provider(.tavily, #"{"results":[]}"#) { #expect($0.value(forHTTPHeaderField: "Authorization") == "Bearer k") }.search("q")
        _ = try await provider(.rustxng, #"{"results":[]}"#) {
            #expect($0.url?.absoluteString == "http://127.0.0.1:29483/search?q=c%2B%2B%20%26&format=json&max_results=10")
        }.search("c++ &")
        #expect(WebService.allCases.filter { $0.provider(key: nil, address: "") == nil } == [.exa, .tavily])
    }
}

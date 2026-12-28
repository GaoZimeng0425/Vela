import Foundation
import Testing
@testable import WebAccess

@Suite("RustXNG 适配器")
struct RustXNGTests {
    private func provider(_ transport: FakeTransport, address: String = "http://127.0.0.1:29483/")
        throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.rustxng.provider(key: nil, address: address, transport: transport))
    }

    @Test("地址:http 只许本机回环,https 任意;带账号、参数的不收")
    func addresses() {
        for good in ["http://127.0.0.1:29483", "http://localhost:29483/", "http://[::1]:1", "https://rx.example.com/base"] {
            #expect(RustXNG.baseURL(good) != nil, "\(good)")
        }
        for bad in ["", "http://192.168.1.2:29483", "http://rx.example.com", "ftp://127.0.0.1", "http://u:p@127.0.0.1",
                    "https://rx.example.com?token=1", "127.0.0.1:29483"] {
            #expect(RustXNG.baseURL(bad) == nil, "\(bad)")
        }
    }

    @Test("搜索:GET /search,加号按 %2B 发")
    func search() async throws {
        let transport = FakeTransport(#"{"results":[{"url":"https://a.com","title":"甲","content":"摘要"}]}"#)
        let hits = try await provider(transport).search("c++ & 中文")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path() == "/search")
        #expect(request.url?.query(percentEncoded: true)?.contains("c%2B%2B") == true)
        #expect(request.query["q"] == "c++ & 中文")
        #expect(request.query["format"] == "json")
        #expect(request.query["max_results"] == "10")
        #expect(hits.first?.summary == "摘要")
    }

    @Test("读网页:GET /scrape 不限字数;502 带原因;status 不是 ok 也算读不到")
    func scrape() async throws {
        let transport = FakeTransport(#"{"status":"ok","title":"甲","markdown":"正文"}"#)
        #expect(try await provider(transport).fetch("https://a.com/?x=1&y=2") == WebPage(title: "甲", text: "正文"))
        let request = try #require(transport.requests.first)
        #expect(request.url?.path() == "/scrape")
        #expect(request.query["url"] == "https://a.com/?x=1&y=2")
        #expect(request.query["formats"] == "markdown")
        #expect(request.query["max_chars"] == "0")
        let proxied = try provider(FakeTransport(status: 502, #"{"error":"proxy configured","error_kind":"ssrf"}"#))
        #expect(await failureKind { try await proxied.fetch("https://a.com") } == .unreadable("ssrf:proxy configured"))
        let inline = try provider(FakeTransport(#"{"status":"error","error":"403","error_kind":"upstream"}"#))
        #expect(await failureKind { try await inline.fetch("https://a.com") } == .unreadable("upstream:403"))
    }

    @Test("连不上时提示它可能没在跑;超时照实说;坏返回")
    func failures() async throws {
        let down = try provider(FakeTransport { _ in throw WebTransportError.unreachable("Could not connect") })
        do {
            _ = try await down.search("a")
            Issue.record("该抛错")
        } catch {
            #expect(error.localizedDescription.contains("RustXNG"))
            #expect(error.localizedDescription.contains("没在跑"))
        }
        let slow = try provider(FakeTransport { _ in throw WebTransportError.timeout })
        #expect(await failureKind { try await slow.search("a") } == .timeout)
        let huge = try provider(FakeTransport { _ in throw WebTransportError.tooLarge })
        #expect(await failureKind { try await huge.fetch("https://a.com") } == .tooLarge)
        let garbage = try provider(FakeTransport("x"))
        #expect(await failureKind { try await garbage.search("a") } == .badResponse)
    }
}

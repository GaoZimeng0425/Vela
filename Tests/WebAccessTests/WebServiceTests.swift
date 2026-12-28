import Foundation
import Testing
@testable import WebAccess

@Suite("联网服务登记表与共同规矩")
struct WebServiceTests {
    @Test("五家,默认 Parallel 排第一")
    func registry() {
        #expect(WebService.all.map(\.id) == ["parallel", "firecrawl", "exa", "tavily", "rustxng"])
        #expect(WebService.all.allSatisfy { !$0.name.isEmpty && !$0.searchSummary.isEmpty && !$0.fetchSummary.isEmpty })
    }

    @Test("key 只发给它自己那一家,不进别家的请求,也不进错误文字")
    func keyStaysHome() async throws {
        let secret = "sk-very-secret-123"
        for service in WebService.all where service.id != "rustxng" {
            let transport = FakeTransport(status: 400, #"{"error":"bad \#(secret)","message":"bad \#(secret)"}"#)
            let provider = try #require(service.provider(key: secret, address: nil, transport: transport))
            do {
                _ = try await provider.search("x")
                Issue.record("\(service.id) 该抛错")
            } catch {
                #expect(!error.localizedDescription.contains(secret), "\(service.id)")
                #expect(error.localizedDescription.contains(service.name))
            }
            let request = try #require(transport.requests.first)
            #expect(request.url?.scheme == "https")
            #expect(request.url?.absoluteString.contains(secret) == false)
            #expect(request.httpBody.map { String(decoding: $0, as: UTF8.self) }?.contains(secret) != true)
        }
        let local = FakeTransport(#"{"results":[]}"#)
        let rustxng = try #require(WebService.rustxng.provider(key: secret, address: "http://127.0.0.1:1", transport: local))
        _ = try await rustxng.search("x")
        #expect(local.requests.first?.allHTTPHeaderFields?.values.contains { $0.contains(secret) } != true)
    }

    @Test("结果最多 10 条、摘要最多 800 字,网址不像样的丢掉")
    func limits() async throws {
        let items = (0..<15).map { #"{"url":"https://a.com/\#($0)","title":"t","content":"\#(String(repeating: "字", count: 900))"}"# }
        let body = #"{"results":[{"url":"javascript:alert(1)"},{"url":"https://a.com/a b"},"# + items.joined(separator: ",") + "]}"
        let provider = try #require(WebService.tavily.provider(key: "k", address: nil, transport: FakeTransport(body)))
        let hits = try await provider.search("x")
        #expect(hits.count == 10)
        #expect(hits.first?.url == "https://a.com/0")
        #expect(hits.first?.summary.count == 800)
    }

    @Test("接口回的原文截短、去掉控制字符")
    func cleanedMessages() async throws {
        let long = String(repeating: "a", count: 600)
        let provider = try #require(WebService.exa.provider(
            key: "k", address: nil, transport: FakeTransport(status: 500, #"{"error":"x\u0007\n\#(long)"}"#)))
        guard case .rejected(500, let message) = await failureKind({ try await provider.search("a") }) else {
            Issue.record("该是 rejected")
            return
        }
        #expect(message.count <= 201)
        #expect(!message.unicodeScalars.contains { $0.value < 0x20 })
    }

    @Test("超时按操作定:搜索 30 秒,读网页 60 秒")
    func timeouts() async throws {
        let transport = FakeTransport(#"{"results":[{"url":"u","raw_content":"t"}]}"#)
        let provider = try #require(WebService.tavily.provider(key: "k", address: nil, transport: transport))
        _ = try await provider.search("a")
        _ = try await provider.fetch("https://a.com")
        #expect(transport.requests.map(\.timeoutInterval) == [30, 60])
    }
}

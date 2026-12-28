import Foundation
import Testing
@testable import WebAccess

@Suite("联网适配器:评审补的几条")
struct WebReviewTests {
    private func provider(_ id: String, _ transport: FakeTransport) throws -> any WebSearchProvider & WebFetchProvider {
        try #require(WebService.named(id)?.provider(key: "k-test", address: nil, transport: transport))
    }

    private func event(_ text: String) -> String {
        #"{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"results":[{"url":"https://a.com","title":"甲","full_content":"\#(text)"}]}}}"#
    }

    @Test("SSE 只按 \\n 切:正文里的 U+2028、U+2029、U+0085 原样带出", arguments: ["\u{2028}", "\u{2029}", "\u{85}"])
    func separatorsInText(_ separator: String) async throws {
        let body = "event: message\ndata: \(event("上\(separator)下"))\n\n"
        let page = try await provider("parallel", FakeTransport(body)).fetch("https://a.com")
        #expect(page.text == "上\(separator)下")
    }

    @Test("SSE:CRLF 行尾;一个 event 的多行 data 拼起来")
    func crlfAndMultiline() async throws {
        let crlf = "event: message\r\ndata: \(event("甲"))\r\n\r\n"
        #expect(try await provider("parallel", FakeTransport(crlf)).fetch("https://a.com").text == "甲")
        let json = event("乙").replacingOccurrences(of: #""result":"#, with: "\"result\":\ndata: ")
        let split = "data: {\"method\":\"ping\"}\n\nevent: message\ndata: \(json)\n\n"
        #expect(try await provider("parallel", FakeTransport(split)).fetch("https://a.com").text == "乙")
    }

    @Test("Firecrawl:title 是字符串或数组都认")
    func firecrawlTitle() async throws {
        for title in [#""甲""#, #"["甲","乙"]"#] {
            let transport = FakeTransport(#"{"success":true,"data":{"markdown":"正文","metadata":{"title":\#(title),"statusCode":200}}}"#)
            #expect(try await provider("firecrawl", transport).fetch("https://a.com") == WebPage(title: "甲", text: "正文"))
        }
    }

    @Test("Firecrawl:目标网页回 400 以上按读不到报")
    func firecrawlStatus() async throws {
        let transport = FakeTransport(#"{"success":true,"data":{"markdown":"Not Found","metadata":{"statusCode":404}}}"#)
        let firecrawl = try provider("firecrawl", transport)
        #expect(await failureKind { try await firecrawl.fetch("https://a.com") } == .unreadable("HTTP 404"))
    }

    @Test("Exa 读网页要带链接的正文;Tavily 搜索要发布日期")
    func requestFields() async throws {
        let exa = FakeTransport(#"{"results":[{"text":"正文"}]}"#)
        _ = try await provider("exa", exa).fetch("https://a.com")
        #expect((exa.requests.first?.bodyJSON["text"] as? [String: Any])?["linkStyle"] as? String == "full")
        let tavily = FakeTransport(#"{"results":[]}"#)
        _ = try await provider("tavily", tavily).search("x")
        #expect(tavily.requests.first?.bodyJSON["include_published_date"] as? Bool == true)
    }

    @Test("403 带上服务的原话;服务说的话标成外部内容、换掉引用记号")
    func serviceWords() async throws {
        for (status, body) in [(403, #"{"error":"plan has no extract ⟦secret:1⟧"}"#), (500, #"{"error":"boom ⟦secret:1⟧"}"#)] {
            let tavily = try provider("tavily", FakeTransport(status: status, body))
            do {
                _ = try await tavily.search("x")
                Issue.record("该失败")
            } catch {
                let said = error.localizedDescription
                #expect(said.contains("HTTP \(status)") && said.contains(status == 403 ? "plan has no extract" : "boom"), "\(said)")
                #expect(said.contains("外部内容") && !said.contains("⟦"), "\(said)")
            }
        }
    }

    @Test("设置页的说明搜索与读网页分开写")
    func summaries() {
        for service in WebService.all {
            #expect(!service.searchSummary.contains("读网页"), "\(service.id)")
            #expect(service.searchSummary != service.fetchSummary, "\(service.id)")
        }
    }
}

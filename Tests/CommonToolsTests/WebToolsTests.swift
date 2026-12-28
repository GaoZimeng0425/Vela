import AgentCore
import Foundation
import Testing
import WebAccess
@testable import CommonTools

@Suite("web_search 与 web_fetch")
struct WebToolsTests {
    /// 真适配器,读固定的回应
    private func answering(_ reply: String) -> @Sendable (WebUse) -> (any WebProvider)? {
        { _ in
            WebService.tavily.provider(key: "k", address: "") { request in
                let response = HTTPURLResponse(url: try #require(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)
                return (Data(reply.utf8), try #require(response))
            }
        }
    }

    @Test("搜索:标题、网址、摘要都在,没结果说一声")
    func search() async {
        let tool = WebSearchTool(provider: answering(#"{"results":[{"url":"https://a.com","title":"T","content":"S"}]}"#))
        let found = await tool.execute(ToolCall(name: "web_search", args: ["query": "q"]))
        #expect(found.ok && found.detail.contains("T\nhttps://a.com") && found.detail.hasSuffix("S"))
        let nothing = await WebSearchTool(provider: answering(#"{"results":[]}"#)).execute(ToolCall(name: "web_search", args: ["query": "q"]))
        #expect(nothing.detail.contains("没有搜到"))
    }

    @Test("长网页一次两万字,写明从哪接着读")
    func paging() async {
        let text = String(repeating: "字", count: 20000) + "尾"
        let tool = WebFetchTool(provider: answering(#"{"results":[{"raw_content":"\#(text)"}]}"#))
        let first = await tool.execute(ToolCall(name: "web_fetch", args: ["url": "https://a.com"]))
        #expect(first.detail.contains("接着读用 start=20000") && !first.detail.contains("尾"))
        let rest = await tool.execute(ToolCall(name: "web_fetch", args: ["url": "https://a.com", "start": "20000"]))
        #expect(rest.detail.hasSuffix("\n尾") && !rest.detail.contains("接着读"))
    }

    @Test("没填 key 说清去哪填;缺参数当场报错")
    func missing() async {
        let unset = WebFetchTool { _ in nil }
        #expect(await unset.execute(ToolCall(name: "web_fetch", args: ["url": "https://a.com"])).detail.contains("「联网」页"))
        #expect(await !unset.execute(ToolCall(name: "web_fetch", args: [:])).ok)
        #expect(await !WebSearchTool { _ in nil }.execute(ToolCall(name: "web_search", args: [:])).ok)
    }
}

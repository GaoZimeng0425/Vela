import Testing
@testable import AgentCore

@Suite("读网页的放行规则")
struct WebFetchRuleTests {
    private func judge(_ url: String, seen: Bool = false) -> GateJudgement {
        WebFetchRule().judge(ToolCall(name: "web_fetch", args: ["url": url]), in: GateScene(seenAddress: { _ in seen }))
    }

    @Test("出现过的直接读;没出现过的问,能按主机始终允许")
    func asks() throws {
        #expect(judge("https://a.com/x", seen: true) == .pass)
        guard case .ask(let asks) = judge("https://A.com/x?d=1#f") else {
            Issue.record("该问")
            return
        }
        let ask = try #require(asks.first)
        #expect(ask.kind == GateClass(key: "web-fetch:a.com", scope: "读 a.com 的网页"))
        #expect(ask.always == AlwaysRule(key: "web-fetch:a.com", scope: "读 a.com 的网页"))
        #expect(ask.detail == "https://a.com/x?d=1")
        #expect(!ask.question.contains("\n"))
        #expect(AlwaysRuleLabel.describe("web-fetch:a.com") == AlwaysRuleLabel(kind: "网页", target: "a.com"))
    }

    @Test("不收的网址当场拒,出现过也一样")
    func rejects() {
        for url in ["http://127.0.0.1/", "ftp://a.com", "", "https://a.com/?k=⟦secret:1⟧"] {
            guard case .reject = judge(url, seen: true) else {
                Issue.record("该拒:\(url)")
                continue
            }
        }
    }

    @Test("别的工具不管;默认一个网址都没出现过")
    func scope() {
        #expect(WebFetchRule().judge(ToolCall(name: "web_search", args: ["query": "x"]), in: GateScene()) == .pass)
        guard case .ask = WebFetchRule().judge(ToolCall(name: "web_fetch", args: ["url": "https://a.com"]), in: GateScene())
        else {
            Issue.record("默认该问")
            return
        }
    }
}

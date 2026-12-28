import Testing
@testable import AgentCore

@Suite("网址检查:评审补的几条")
struct WebReviewAddressTests {
    private func checked(_ raw: String) -> WebAddress? {
        if case .success(let address) = WebAddress.check(raw) { return address }
        return nil
    }

    @Test("认网址是线性的:很长的串 1 秒内认完", .timeLimit(.minutes(3)), arguments: [
        String(repeating: "a", count: 100_000),
        String(repeating: "abc123XYZ9", count: 10_000),
        "https://a.com/x" + String(repeating: ".", count: 20_000),
    ])
    func linear(_ text: String) {
        let spent = ContinuousClock().measure { _ = SeenWebAddresses.addresses(in: text) }
        #expect(spent < .seconds(1), "\(text.prefix(20))… 用了 \(spent)")
    }

    @Test("发出去的就是归一化后的写法", arguments: [
        ("https://a.com:443/x?", "https://a.com/x"),
        ("http://a.com:80/x", "http://a.com/x"),
        ("https://a.com/x///", "https://a.com/x/"),
        ("https://a.com/%e4%b8%ad?q=%3d", "https://a.com/%E4%B8%AD?q=%3D"),
        ("HTTPS://A.com./x#f", "https://a.com/x"),
        ("https://a.com:8443/x", "https://a.com:8443/x"),
        ("https://[2606:4700::1111]:443/", "https://[2606:4700::1111]/"),
    ])
    func sent(raw: String, expected: String) {
        #expect(checked(raw)?.sent == expected)
    }

    @Test("只去掉本协议自己的默认端口", arguments: [
        ("https://a.com:80/x", "http://a.com/x"), ("http://a.com:443/x", "https://a.com/x"),
    ])
    func otherDefaultPort(raw: String, plain: String) throws {
        let asked = try #require(checked(raw))
        #expect(asked.sent == raw)
        var seen = SeenWebAddresses()
        seen.add(plain)
        #expect(!seen.covers(asked))
    }

    @Test("本机与内网再补几种写法", arguments: [
        "http://nas.lan/", "http://pi.home./", "http://jira.corp/", "http://db.localdomain/",
        "http://[::ffff:0:127.0.0.1]/", "http://[64:ff9b:1::7f00:1]/",
    ])
    func refused(_ raw: String) {
        #expect(checked(raw) == nil, "\(raw)")
    }

    private func ask(_ url: String) -> GateAsk? {
        guard case .ask(let asks) = WebFetchRule().judge(ToolCall(name: "web_fetch", args: ["url": url]), in: GateScene())
        else { return nil }
        return asks.first
    }

    @Test("路径或参数里嵌着另一个网址:每次都问,不给始终允许", arguments: [
        "https://a.com/r?u=https://evil.com/x", "https://a.com/r?u=https%3A%2F%2Fevil.com%2Fx",
        "https://a.com/r?u=https%253A%252F%252Fevil.com", "https://a.com/save/https://evil.com/?d=1",
        "https://a.com/r?u=//evil.com/x", "https://a.com/r?u=evil.com%2Fsecret",
    ])
    func embedded(_ url: String) {
        #expect(ask(url) != nil && ask(url)?.always == nil, "\(url)")
    }

    @Test("寻常的网址照旧能始终允许", arguments: [
        "https://a.com/docs/index.html?q=swift+testing", "https://a.com/r?file=readme.md&v=1.2.3",
    ])
    func ordinary(_ url: String) {
        #expect(ask(url)?.always != nil, "\(url)")
    }
}

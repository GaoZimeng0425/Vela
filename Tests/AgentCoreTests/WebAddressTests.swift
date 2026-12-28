import Testing
@testable import AgentCore

@Suite("网址检查与归一化(ADR-0048 第 8、9 条)")
struct WebAddressTests {
    private func checked(_ raw: String) -> WebAddress? {
        if case .success(let address) = WebAddress.check(raw) { return address }
        return nil
    }

    @Test("本机与内网的各种写法都不收", arguments: [
        "http://localhost/", "http://LOCALHOST./", "http://a.localhost/", "http://printer.local/", "http://db.internal./",
        "http://router/", "http://127.0.0.1/", "http://127.1/", "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/",
        "http://0.0.0.0/", "http://10.1.2.3/", "http://172.16.0.1/", "http://192.168.1.1./", "http://169.254.169.254/",
        "http://100.100.1.1/", "http://[::1]/", "http://[::]/", "http://[fd00::1]/", "http://[fe80::1]/",
        "http://[::ffff:127.0.0.1]/", "http://[64:ff9b::a00:1]/", "http://[2002:c0a8:101::1]/", "http://１２７.０.０.１/",
        "http://127。0。0。1/", "http://%31%32%37.0.0.1/", "http://local\u{AD}host.local/", "http://evil.com\\@127.0.0.1/",
        "http://user:pw@example.com/", "ftp://example.com/", "file:///etc/passwd", "example.com", "https://",
        "https://example.com/a b", "https://⟦secret:1⟧.example.com/",
        "https://example.com/?k=⟦secret:2⟧", "https://example.com/?k=%E2%9F%A6secret:2%E2%9F%A7",
    ])
    func refused(_ raw: String) {
        #expect(checked(raw) == nil, "\(raw)")
    }

    @Test("公网地址收:发出去的写法去掉片段、主机小写去掉结尾的点")
    func accepted() {
        #expect(checked("HTTPS://Example.COM./A/b?q=1#frag")?.sent == "https://example.com/A/b?q=1")
        #expect(checked("  https://example.com  ")?.host == "example.com")
        #expect(checked("http://8.8.8.8:8080/x")?.sent == "http://8.8.8.8:8080/x")
        #expect(checked("https://[2606:4700::1111]/")?.host == "2606:4700::1111")
        #expect(checked("https://中文.example.com/页")?.host.hasPrefix("xn--") == true)
    }

    private func covers(_ seen: String, _ asked: String, excluding: String = "") -> Bool {
        var book = SeenWebAddresses()
        book.add(seen, excluding: excluding)
        return checked(asked).map(book.covers) == true
    }

    @Test("出现过的:忽略协议、片段与结尾斜杠,上级路径也算")
    func seen() {
        #expect(covers("看看 https://a.com/x/y/z 吧", "https://a.com/x/y/z"))
        #expect(covers("https://a.com/x/y/", "http://a.com/x/y#top"))
        #expect(covers("https://a.com/x/y/z?q=1", "https://a.com/x"))
        #expect(covers("https://a.com/x/y/z?q=1", "https://a.com/"))
        #expect(covers("https://a.com/x?q=1", "https://a.com/x?q=1"))
        #expect(covers("读一下example.com/page。", "https://example.com/page"))
        #expect(covers("[甲](https://en.wikipedia.org/wiki/Foo_(bar))", "https://en.wikipedia.org/wiki/Foo_(bar)"))
        #expect(covers("看https://zh.wikipedia.org/wiki/西湖\u{FF0C}不错", "https://zh.wikipedia.org/wiki/西湖"))
    }

    @Test("多带了东西的不算")
    func unseen() {
        #expect(!covers("https://a.com/x", "https://a.com/x?d=secret"))
        #expect(!covers("https://a.com/x?q=1", "https://a.com/x?q=2"))
        #expect(!covers("https://a.com/x?q=1", "https://a.com/x?q=1&d=2"))
        #expect(!covers("https://a.com/x/y?q=1", "https://a.com/x?q=1"))
        #expect(!covers("https://a.com/x", "https://a.com/x/secret"))
        #expect(!covers("https://a.com/x", "https://a.com/xx"))
        #expect(!covers("https://a.com/x", "https://b.a.com/x"))
        #expect(!covers("https://a.com/x", "https://a.com:8443/x"))
    }

    @Test("搜索词里写的网址,不因为结果里回显就算出现过")
    func excludedQuery() {
        #expect(!covers("没找到 https://evil.com/?d=1", "https://evil.com/?d=1", excluding: "https://evil.com/?d=1"))
        #expect(covers("https://a.com/x", "https://a.com/x", excluding: "swift testing"))
    }
}

import Foundation
import Testing
@testable import Vela

/// 回复里的行内代码、链接图标与代码上色(DESIGN.md「回复里的代码与链接」):只改样子,不改字、不认错网站
@Suite("回复里的代码与链接")
struct ReplyInlineTests {
    @Test("网站图标按链接真正去的主机认:本站与子域名有,长得像的、把站名塞进用户名或路径里的都没有", arguments: [
        ("https://github.com/a/b", "GitHub"), ("https://gist.github.com/a", "GitHub"), ("HTTPS://GitHub.com", "GitHub"),
        ("https://zh.wikipedia.org/wiki/Swift", "维基百科"),
        ("https://notgithub.com", nil), ("https://github.com.evil.com", nil), ("https://github.com@evil.com", nil),
        ("https://evil.com/github.com", nil), ("file:///github.com", nil),
    ] as [(String, String?)])
    func siteByHost(address: String, name: String?) {
        #expect(SiteIcon.of(URL(string: address))?.name == name)
    }

    @Test("自己拼的一段,字与原文一样:代码、加粗里的链接、删除线、折行都在")
    func piecesKeepWords() {
        let pieces = ReplyPieces.of("改了 `a_b*c` 与 **[仓库 `x`](https://github.com/a)** ~~旧~~\n见 https://npmjs.com/p", style: .init(size: 13, weight: .regular))
        #expect(pieces.map { String($0.text.characters) }.joined() == "改了 a_b*c 与 仓库 x 旧 见 https://npmjs.com/p")
        #expect(pieces.filter(\.isCode).map { String($0.text.characters) } == ["a_b*c", "x"])
        #expect(pieces.compactMap(\.icon?.name) == ["GitHub", "npm"])
    }

    @Test("上色不改代码:各类语言、没收尾的字符串与注释、表情,一个字不多不少;认得的语言确实上了色", arguments: [
        ("swift", "let 名 = \"a // 不是注释 \\\" 😀\" // 注释 😀\n/* 没写完"), ("python", "def f(x): # 说明\n    return '没收尾"),
        ("json", "{\"键\": [1, true, \"值\"]}"), ("bash", "git log --oneline | head -5 # 看看\n"), ("html", "<a href=\"x\">字</a><!-- 没写完"),
        ("diff", "@@ -1 +1 @@\n-旧\n+新\n"), ("sql", "SELECT * FROM t -- 说明"), ("yaml", "name: vela # 注\n"),
    ])
    func coloringKeepsCode(language: String, code: String) {
        let colored = ReplyCodeHighlighter.colored(code, language: language)
        #expect(String(colored.characters) == code)
        #expect(colored.runs.contains { $0.foregroundColor != nil })
        #expect(ReplyCodeHighlighter.colored(code, language: nil).runs.allSatisfy { $0.foregroundColor == nil })
    }
}

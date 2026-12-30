import Foundation
import Testing
@testable import Memory

/// 全文检索的分词与摘要(ADR-0053 决定 2、5)。
@Suite("SearchTokenizer", .timeLimit(.minutes(5)))
struct SearchTokenizerTests {
    @Test("连续汉字切相邻两字一组;孤立的单独汉字保留自身")
    func hanBigrams() {
        #expect(SearchTokenizer.tokens(of: "周报写好了") == ["周报", "报写", "写好", "好了"])
        #expect(SearchTokenizer.tokens(of: "人") == ["人"])
        // 夹在西文里的孤立汉字:各词之间切开,单字保留
        #expect(SearchTokenizer.tokens(of: "a人b") == ["a", "人", "b"])
    }

    @Test("西文与数字按词;中英混排切开")
    func latinWords() {
        #expect(SearchTokenizer.tokens(of: "fix the login bug") == ["fix", "the", "login", "bug"])
        #expect(SearchTokenizer.tokens(of: "修好login的bug") == ["修好", "login", "的", "bug"])
        #expect(SearchTokenizer.tokens(of: "v2.4 发布") == ["v2", "4", "发布"])
    }

    @Test("NFKC 与大小写折叠:全角字母折成半角,大写折成小写")
    func folding() {
        #expect(SearchTokenizer.tokens(of: "Ｌｏｇｉｎ Login") == ["login", "login"])
        #expect(SearchTokenizer.tokens(of: "＃周报") == ["周报"])
    }

    @Test("标点与空白切开词,不产出空词")
    func separators() {
        #expect(SearchTokenizer.tokens(of: "。。!, ") == [])
        #expect(SearchTokenizer.tokens(of: "清理;桌面") == ["清理", "桌面"])
    }

    // MARK: - 摘要

    private let long = String(repeating: "前", count: 80) + "老王说把周报发过去" + String(repeating: "后", count: 80)

    @Test("摘要:命中处前后各约 60 字,截断处加省略号;多处命中取第一处")
    func snippetCutsAroundHit() {
        let text = SearchIndex.snippet(terms: ["周报"], in: long)
        #expect(text.hasPrefix("…") && text.hasSuffix("…"))
        #expect(text.contains("老王说把周报发过去"))
        #expect(text.count <= 60 + 60 + 2 + "周报".count + 2)
        // 开头就命中:前面没有省略号
        let head = SearchIndex.snippet(terms: ["前"], in: long)
        #expect(!head.hasPrefix("…") && head.hasSuffix("…"))
    }

    @Test("摘要:原样找不到时在折叠文本上找(全半角、大小写);没有命中给开头一段")
    func snippetFallsBackToFolding() {
        #expect(SearchIndex.snippet(terms: ["周报"], in: "Ｌｏｇｉｎ 已上线").contains("login"))
        #expect(SearchIndex.snippet(terms: ["Login"], in: "login 已上线").contains("login"))
        let miss = SearchIndex.snippet(terms: ["不存在的词"], in: long, radius: 10)
        #expect(miss.hasSuffix("…") && miss.count <= 21)
    }
}

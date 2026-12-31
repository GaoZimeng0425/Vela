import Testing
@testable import Vela

/// 正在写的回复:末尾没写完的标记不露出来
@MainActor
@Suite("写到一半的 Markdown", .timeLimit(.minutes(1)))
struct MarkdownTailTests {
    @Test("补上或藏起没写完的标记;写完的原样不动", arguments: [
        ("这是**重点", "这是**重点**"),
        ("这是**重点*", "这是**重点**"),
        ("这是**重点**,", "这是**重点**,"),
        ("这是**", "这是"),
        ("用 `git st", "用 `git st`"),
        ("用 `", "用 "),
        ("用 `a*b` 和", "用 `a*b` 和"),
        ("看[文档](https://a.b/c", "看文档"),
        ("看[文档", "看文档"),
        ("看[文档](https://a.b)", "看[文档](https://a.b)"),
        ("- [x] 做完", "- [x] 做完"),
        ("**看[文档](ht", "**看文档**"),
        ("第一段\n-", "第一段\n"),
        ("第一段\n\n##", "第一段\n\n"),
        ("* 一条", "* 一条"),
        ("一共 12", "一共 12"),
        ("| 甲 | 乙 |\n", ""),
        ("步骤:\n1.", "步骤:\n"),
        ("12", "12"),
        ("2 * 3 = 6", "2 * 3 = 6"),
        ("前文\n\n| 甲 | 乙", "前文\n\n"),
        ("| 甲 | 乙 |\n|--", ""),
        ("| 甲 | 乙 |\n|--|--|\n| 1", "| 甲 | 乙 |\n|--|--|\n"),
        ("```swift\nlet a = **b", "```swift\nlet a = **b"),
        ("```swift\nlet a\n``", "```swift\nlet a\n"),
        ("```\na\n```\n好**的", "```\na\n```\n好**的**"),
    ])
    func mends(_ text: String, _ expected: String) {
        #expect(MarkdownTail.mended(text) == expected)
    }

    @Test("字匀着放出来,最后一个不少;换了一段就直接换")
    func paceReachesTheEnd() async {
        let pace = ReplyPace("开头")
        pace.catchUp(to: "开头" + String(repeating: "字", count: 40))
        #expect(pace.shown.count < 42)
        for _ in 0..<100 where pace.shown.count < 42 { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(pace.shown.count == 42)
        pace.catchUp(to: "另一段")
        #expect(pace.shown == "另一段")
    }
}

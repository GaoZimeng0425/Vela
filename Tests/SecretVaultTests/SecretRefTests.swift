import Testing
@testable import SecretVault

/// 引用的生成、认出与替换(ADR-0040 第 3 节第 2 条):写法 `⟦secret:N⟧`。
/// 嵌套、残缺(`⟦secret:` 后面没闭合)、负数与非数字、文本里碰巧有 `⟦` 都不能认出错来。
@Suite("SecretRef", .timeLimit(.minutes(1)))
struct SecretRefTests {
    @Test("生成:序号写成 ⟦secret:N⟧;序号从 1 起,0 与负数不成引用")
    func generation() {
        #expect(SecretRef(id: 7)?.text == "⟦secret:7⟧")
        #expect(SecretRef(id: 1)?.text == "⟦secret:1⟧")
        #expect(SecretRef(id: 0) == nil)
        #expect(SecretRef(id: -1) == nil)
    }

    @Test("认出:全文的引用按首次出现顺序去重;前导零照认,007 与 7 是同一个引用")
    func allRefs() {
        let three = SecretRef(id: 3)!
        let twelve = SecretRef(id: 12)!
        let text = "开头 ⟦secret:3⟧ 中间 ⟦secret:12⟧ 重复 ⟦secret:3⟧ 结尾"
        #expect(SecretRef.all(in: text) == [three, twelve])
        #expect(SecretRef.all(in: "没有引用的一句话") == [])
        #expect(SecretRef.all(in: "⟦secret:007⟧ 与 ⟦secret:7⟧") == [SecretRef(id: 7)!])
    }

    @Test("嵌套:外层不成引用,内层照认")
    func nested() {
        #expect(SecretRef.all(in: "⟦secret:⟦secret:2⟧⟧") == [SecretRef(id: 2)!])
    }

    @Test("残缺与非数字都算没有引用,替换时原样保留", arguments: [
        "⟦secret:12",                     // 没闭合
        "⟦secret:⟧",                      // 空序号
        "⟦secret:-1⟧",                    // 负数
        "⟦secret:0⟧",                     // 序号从 1 起
        "⟦secret:abc⟧",                   // 非数字
        "⟦secret:1.5⟧",                   // 数字后面夹着别的字符
        "⟦secret: 7⟧",                    // 数字前有空白
        "⟦secret:99999999999999999999⟧",  // 超出整数范围
        "⟦secret7⟧",                      // 少了冒号
    ])
    func malformed(_ text: String) {
        #expect(SecretRef.all(in: text).isEmpty)
        #expect(SecretRef.replacing(in: text) { _ in "X" } == text)
    }

    @Test("文本里碰巧有 ⟦ 或别的括号不影响")
    func strayBrackets() {
        let text = "花括号 ⟦ 与 ⟧ 还有 ⟦⟧ 和 ⟦secret⟧ 都不动"
        #expect(SecretRef.all(in: text).isEmpty)
        #expect(SecretRef.replacing(in: text) { _ in "!" } == text)
    }

    @Test("替换:每个出现各调一次闭包(重复引用不合并);nil 原样保留;换进去的内容不再回扫")
    func replacing() {
        let text = "用 ⟦secret:1⟧ 调接口,再来一次 ⟦secret:1⟧ 与 ⟦secret:2⟧"
        var asked: [Int] = []
        let out = SecretRef.replacing(in: text) { ref in
            asked.append(ref.id)
            return "<\(ref.id)>"
        }
        #expect(out == "用 <1> 调接口,再来一次 <1> 与 <2>")
        #expect(asked == [1, 1, 2])

        let kept = SecretRef.replacing(in: "密码 ⟦secret:5⟧ 不在库") { _ in nil }
        #expect(kept == "密码 ⟦secret:5⟧ 不在库")
    }

    @Test("换进去的内容恰好长得像引用也不会被再认一遍")
    func noRescan() {
        var calls = 0
        let out = SecretRef.replacing(in: "⟦secret:1⟧") { _ in
            calls += 1
            return "⟦secret:9⟧"
        }
        #expect(out == "⟦secret:9⟧")
        #expect(calls == 1)
    }

    @Test("两个引用紧挨着各认各的;闭标多一个只留多的那个;全角数字不算序号")
    func adjacencyAndLookalikes() {
        #expect(SecretRef.all(in: "⟦secret:1⟧⟦secret:2⟧") == [SecretRef(id: 1)!, SecretRef(id: 2)!])
        #expect(SecretRef.replacing(in: "⟦secret:1⟧⟦secret:2⟧") { "<\($0.id)>" } == "<1><2>")
        #expect(SecretRef.all(in: "⟦secret:1⟧⟧") == [SecretRef(id: 1)!])
        #expect(SecretRef.replacing(in: "⟦secret:1⟧⟧") { _ in "X" } == "X⟧")
        #expect(SecretRef.all(in: "⟦secret:１２⟧").isEmpty)
    }

    @Test("没有引用的文本原样返回")
    func plain() {
        let text = "普通一句话,123 与 abc,没有引用"
        #expect(SecretRef.replacing(in: text) { _ in "!" } == text)
    }
}

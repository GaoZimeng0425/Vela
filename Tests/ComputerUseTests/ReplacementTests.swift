import Foundation
import Testing
@testable import ComputerUse

/// replaceSinceCapture:删除区间计算(纯函数)+ 端到端替换语义。
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ReplacementTests {

    // MARK: 删除区间计算(选中长度 / 末尾删除策略)

    @Test func planner_zeroLedger_insertOnly() {
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 0,
                                        currentValue: "hello",
                                        selectedText: nil) == .insertOnly)
        // 即使有选区,没注入过也不做替换(避免吃掉用户自选内容)
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 0,
                                        currentValue: "hello",
                                        selectedText: "hel") == .insertOnly)
    }

    @Test func planner_selectionCoversInjection_replaceSelection() {
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 3,
                                        currentValue: "xabc",
                                        selectedText: "abc") == .replaceSelection(backspaces: 1))
    }

    @Test func planner_tailDeletion_withClamping() {
        // 正常:删尾 3
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 3,
                                        currentValue: "xabc",
                                        selectedText: nil) == .deleteTail(count: 3))
        // 用户手动删过:当前值比账目短 → 钳制
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 10,
                                        currentValue: "ab",
                                        selectedText: nil) == .deleteTail(count: 2))
        // 空字符串值同样钳到 0
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 5,
                                        currentValue: "",
                                        selectedText: nil) == .deleteTail(count: 0))
    }

    @Test func planner_unreadableValue_trustsLedger() {
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 7,
                                        currentValue: nil,
                                        selectedText: nil) == .deleteTail(count: 7))
    }

    @Test func planner_emptySelectionIsNotASelection() {
        #expect(ReplacementPlanner.plan(injectedUTF16Count: 2,
                                        currentValue: "ab",
                                        selectedText: "") == .deleteTail(count: 2))
    }

    // MARK: 端到端:AX 目标

    @Test func replace_deletesInjectedTail_andWritesFinal() async {
        let (injector, element, _, pasteboard, poster) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("部分")   // 值:部分
        _ = await injector.inject("结果")   // 值:部分结果

        let outcome = await injector.replaceSinceCapture(with: "终稿")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "终稿") // 旧部分结果全删
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)
    }

    @Test func replace_preservesUserTextBeforeCapturePoint() async {
        let (injector, element, _, _, _) = makeInjector(element: MockAXElement(value: "用户先写的"))
        injector.captureTarget()
        _ = await injector.inject("结果")

        let outcome = await injector.replaceSinceCapture(with: "终稿")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "用户先写的终稿")
    }

    @Test func replace_usesSelectionWhenAppSelectedThePartial() async {
        // 场景:app 自己把部分结果选中了(IME 式)→ 按选区替换
        let (injector, element, _, _, _) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("abc")
        element?.selectionRange = NSRange(location: 0, length: 3) // app 侧选中 "abc"

        let outcome = await injector.replaceSinceCapture(with: "XYZ")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "XYZ")
        #expect(element?.operations.contains("writeSelectedRange") == false) // 选区路径不需要选尾
    }

    @Test func replace_resetsLedgerToFinal_supportsReFinalize() async {
        let (injector, element, _, _, _) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("第一版")
        _ = await injector.replaceSinceCapture(with: "第二版")

        // 再次 finalize:只替换「第二版」
        let outcome = await injector.replaceSinceCapture(with: "第三版")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "第三版")
    }

    @Test func replace_withNoLedger_justInjects() async {
        let (injector, element, _, _, poster) = makeInjector(element: MockAXElement(value: "hello"))
        injector.captureTarget()
        // 没有注入过任何部分结果

        let outcome = await injector.replaceSinceCapture(with: " world")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "hello world")
        #expect(poster.backspacesPosted == 0)
    }

    @Test func replace_clampsWhenUserDeletedOurText() async {
        let (injector, element, _, _, poster) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("abcdef") // 账目 6
        element?.value = "ab"               // 用户手删了大部分

        let outcome = await injector.replaceSinceCapture(with: "Z")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "Z") // 账目 6 钳到当前值长度 2,删 "ab" 写 "Z"
        #expect(poster.backspacesPosted == 0) // AX 路径没走事件删除
    }

    @Test func replace_axFakeSuccess_fallsToBackspaceAndPaste() async {
        // AX 替换假成功(ack 但值不变)→ 事件退格删除 + paste 兜底
        let (injector, element, _, pasteboard, poster) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("部分") // AX 落地,账目 2
        element?.dropsSelectedTextWrites = true // 之后 AX 写开始假成功
        element?.selectionRange = nil

        let outcome = await injector.replaceSinceCapture(with: "终稿")

        #expect(outcome == .injectedPaste)
        #expect(poster.backspacesPosted == "部分".utf16.count)
        #expect(pasteboard.writeCalls == ["终稿"])
        #expect(poster.cmdVCount == 1)
    }

    @Test func replace_noElement_backspacesThenPaste() async {
        // 无 AX 元素(Electron 常见):按账本退格 + paste
        let (injector, _, _, pasteboard, poster) = makeInjector(element: nil)
        injector.captureTarget()
        _ = await injector.inject("abc")

        let outcome = await injector.replaceSinceCapture(with: "xyz")

        #expect(outcome == .injectedPaste)
        #expect(poster.backspacesPosted == 3)
        // 部分结果("abc")当初也是 paste 通道写入的
        #expect(pasteboard.writeCalls == ["abc", "xyz"])
    }

    @Test func replace_keystrokeFallbackWhenPasteFails() async {
        let (injector, _, _, pasteboard, poster) = makeInjector(element: nil)
        pasteboard.writeShouldFail = true
        injector.captureTarget()
        _ = await injector.inject("abc")

        let outcome = await injector.replaceSinceCapture(with: "xyz")

        #expect(outcome == .injectedKeystroke)
        #expect(poster.backspacesPosted == 3)
        #expect(poster.typedTexts.last == "xyz")
    }

    @Test func replace_needsEventAccessWhenDeletingViaEvents() async {
        let (injector, _, _, _, poster) = makeInjector(element: nil)
        poster.canPostEvents = false
        injector.captureTarget()
        _ = await injector.inject("abc")
        poster.canPostEvents = false

        let outcome = await injector.replaceSinceCapture(with: "xyz")

        #expect(outcome == .failed(reason: "input_access_denied"))
        #expect(poster.backspacesPosted == 0)
    }

    @Test func replace_tooLongFails() async {
        let (injector, _, _, _, _) = makeInjector()
        injector.captureTarget()

        let outcome = await injector.replaceSinceCapture(with: String(repeating: "a", count: 5_001))

        #expect(outcome == .failed(reason: "text_too_long_5001"))
    }

    // MARK: 写后读回校验(纯函数,NemoNoise axWriteChanged 同款)

    @Test func axWriteChangedSemantics() {
        #expect(AXVerification.axWriteChanged(beforeValue: "a", afterValue: "b") == true)  // 落地
        #expect(AXVerification.axWriteChanged(beforeValue: "a", afterValue: "a") == false) // 假成功
        #expect(AXVerification.axWriteChanged(beforeValue: nil, afterValue: nil) == nil)   // 未知,信任
        #expect(AXVerification.axWriteChanged(beforeValue: "a", afterValue: nil) == nil)
        #expect(AXVerification.axWriteChanged(beforeValue: nil, afterValue: "b") == nil)
        #expect(AXVerification.axWriteChanged(beforeValue: "", afterValue: "x") == true)
    }
}

import Foundation
import Testing
@testable import ComputerUse

/// 听写中途上屏:只走 AX,不碰剪贴板、不发键盘事件;不能写时返回 false。
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LiveTypingTests {

    @Test func axTarget_typesLive_andFinalReplacesIt() async {
        let (injector, element, _, pasteboard, poster) = makeInjector(element: MockAXElement(value: "前文"))
        injector.captureTarget()

        #expect(await injector.injectLive("你好") == true)
        #expect(await injector.replaceLiveSinceCapture(with: "您好世界") == true)
        #expect(element?.value == "前文您好世界")

        // 终稿按账本删掉实时上屏的部分
        let outcome = await injector.replaceSinceCapture(with: "您好,世界。")
        #expect(outcome == .injectedAX)
        #expect(element?.value == "前文您好,世界。")
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)
    }

    @Test func hostileTarget_refusesLive_withoutTouchingAnything() async {
        let (injector, element, _, pasteboard, poster) = makeInjector(
            element: MockAXElement(value: ""),
            appInfo: AXAppInfo(pid: 101, bundleID: "com.tencent.xinWeChat", chromiumFramework: false))
        injector.captureTarget()

        #expect(await injector.injectLive("消息") == false)
        #expect(await injector.replaceLiveSinceCapture(with: "消息") == false)
        #expect(element?.operations.contains("writeSelected") == false)
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)

        // 松手一次输入(听写流程此时屏上为空 → 走 inject):粘贴一次,剪贴板还原成原件
        let outcome = await injector.inject("消息。")
        #expect(outcome == .injectedPaste)
        #expect(pasteboard.writeCalls == ["消息。"])
        #expect(poster.cmdVCount == 1)
        #expect(poster.backspacesPosted == 0)
        await waitUntilRestore(pasteboard)
        #expect(pasteboard.currentText == "旧剪贴板内容")
    }

    @Test func liveReplaceFailsAfterSelectingTail_collapsesSelection() async {
        let element = MockAXElement(value: "前文")
        let (injector, _, _, _, _) = makeInjector(element: element)
        injector.captureTarget()
        #expect(await injector.injectLive("I scream") == true)

        // 选尾成功、写入失败:已上屏的字不能留在选中态
        element.setSelectedTextFails = true
        #expect(await injector.replaceLiveSinceCapture(with: "Ice cream") == false)
        #expect(element.value == "前文I scream")
        #expect(element.selectedText() == nil)

        // 选中态已收起 → 即使终稿接续增量也不会盖掉已上屏的字
        element.setSelectedTextFails = false
        #expect(await injector.inject(" for ice cream") == .injectedAX)
        #expect(element.value == "前文I scream for ice cream")
    }

    @Test func liveReplaceSilentNoOp_collapsesSelection() async {
        let element = MockAXElement(value: "")
        let (injector, _, _, _, _) = makeInjector(element: element)
        injector.captureTarget()
        #expect(await injector.injectLive("abc") == true)

        element.dropsSelectedTextWrites = true
        #expect(await injector.replaceLiveSinceCapture(with: "xyz") == false)
        #expect(element.value == "abc")
        #expect(element.selectedText() == nil)
    }

    @Test func silentNoOpWrite_refusesLive_noFallbackToPaste() async {
        let element = MockAXElement(value: "")
        element.dropsSelectedTextWrites = true
        element.dropsValueWrites = true
        let (injector, _, _, pasteboard, poster) = makeInjector(element: element)
        injector.captureTarget()

        #expect(await injector.injectLive("你好") == false)
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)
        #expect(poster.typedTexts.isEmpty)
    }

    @Test func noFocusedElement_refusesLive() async {
        let (injector, _, _, pasteboard, _) = makeInjector(element: nil)
        injector.captureTarget()

        #expect(await injector.injectLive("你好") == false)
        #expect(pasteboard.writeCalls.isEmpty)
    }

    @Test func secureField_refusesLive() async {
        let (injector, element, _, _, _) = makeInjector(
            element: MockAXElement(value: "", subrole: "AXSecureTextField"))
        injector.captureTarget()

        #expect(await injector.injectLive("密码") == false)
        #expect(element?.operations.contains("writeSelected") == false)
    }

    @Test func failedLiveWrite_doesNotGrowLedger() async {
        let element = MockAXElement(value: "")
        let (injector, _, _, _, poster) = makeInjector(element: element)
        injector.captureTarget()
        #expect(await injector.injectLive("你好") == true)
        element.setSelectedTextFails = true
        element.setValueTextFails = true
        #expect(await injector.injectLive("世界") == false)
        element.setSelectedTextFails = false

        // 账本只记「你好」(2):终稿替换只删这两个字
        let outcome = await injector.replaceSinceCapture(with: "你好世界")
        #expect(outcome == .injectedAX)
        #expect(element.value == "你好世界")
        #expect(poster.backspacesPosted == 0)
    }
}

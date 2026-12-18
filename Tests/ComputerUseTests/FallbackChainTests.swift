import Testing
@testable import ComputerUse

/// 三级回落顺序与各失败模式的终局判定(Mock AX 树 + mock 剪贴板/事件)。
@Suite(.serialized, .timeLimit(.minutes(1)))
struct FallbackChainTests {

    // MARK: 第 1 级:AX 直写

    @Test func axWriteLands_returnsInjectedAX_andNeverTouchesPasteboard() async {
        let (injector, element, _, pasteboard, poster) = makeInjector()
        injector.captureTarget()

        let outcome = await injector.inject("你好 world")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "你好 world")
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(pasteboard.snapshotCount == 0)
        #expect(poster.cmdVCount == 0)
        #expect(poster.typedTexts.isEmpty)
    }

    @Test func axEmptyFieldFallsBackToValueWrite() async {
        // kAXSelectedText 写失败 + 字段为空 → 路径 B:kAXValue 全量写
        let (injector, element, _, pasteboard, _) = makeInjector()
        element?.setSelectedTextFails = true
        injector.captureTarget()

        let outcome = await injector.inject("abc")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "abc")
        #expect(element?.operations.contains("writeValue") == true)
        #expect(pasteboard.writeCalls.isEmpty)
    }

    @Test func axValueWriteRefusedWhenFieldNonEmpty() async {
        // 字段非空:kAXValue 全量写必须跳过(不覆写用户草稿)
        let (injector, element, _, _, _) = makeInjector(element: MockAXElement(value: "用户草稿"))
        element?.setSelectedTextFails = true
        injector.captureTarget()

        let outcome = await injector.inject("abc")

        #expect(outcome == .injectedPaste) // AX 两条路都没走通 → 回落
        #expect(element?.operations.contains("writeValue") == false)
        #expect(element?.value == "用户草稿")
    }

    // MARK: 假成功检出(写后读回不等 → 降级)

    @Test func axFakeSuccessOnSelectedText_fallsToPaste() async {
        let (injector, element, _, pasteboard, poster) = makeInjector(element: MockAXElement(value: "已有内容"))
        element?.dropsSelectedTextWrites = true // ack .success 但值不变(Electron 式)
        injector.captureTarget()

        let outcome = await injector.inject("新文本")

        #expect(outcome == .injectedPaste)
        #expect(element?.value == "已有内容") // 假成功没落地
        #expect(pasteboard.writeCalls == ["新文本"])
        #expect(poster.cmdVCount == 1)
    }

    @Test func axFakeSuccessOnEmptyValueWrite_fallsToPaste() async {
        let (injector, element, _, _, poster) = makeInjector()
        element?.setSelectedTextFails = true
        element?.dropsValueWrites = true // 路径 B 也假成功
        injector.captureTarget()

        let outcome = await injector.inject("xyz")

        #expect(outcome == .injectedPaste)
        #expect(element?.value == "")
        #expect(poster.cmdVCount == 1)
    }

    @Test func axUnreadableValue_trustsSuccess() async {
        // 写前后值都读不到(nil/nil)→ 结果未知 → 信任 .success
        // (NemoNoise 语义:此时回落会有双插风险;票 A-2 起拆成未验证档)
        let (injector, element, _, pasteboard, _) = makeInjector(element: MockAXElement(value: nil))
        element?.dropsSelectedTextWrites = true // 写 ack 但值仍读不到
        injector.captureTarget()

        let outcome = await injector.inject("opaque")

        #expect(outcome == .injectedAXUnverified)
        #expect(pasteboard.writeCalls.isEmpty)
    }

    // MARK: 第 2 级:⌘V

    @Test func axUnavailable_goesStraightToPaste() async {
        // 无焦点元素(Electron 常见)→ 跳过 AX 直接 paste(NemoNoise 同款)
        let (injector, element, _, pasteboard, poster) = makeInjector(element: nil)
        injector.captureTarget()

        let outcome = await injector.inject("hi")

        #expect(outcome == .injectedPaste)
        #expect(element == nil)
        #expect(pasteboard.writeCalls == ["hi"])
        #expect(poster.cmdVCount == 1)
        #expect(poster.typedTexts.isEmpty)
    }

    @Test func pasteSetupFail_fallsThroughToKeystroke() async {
        // 剪贴板写失败 → 逐字符
        let (injector, element, _, pasteboard, poster) = makeInjector(element: nil)
        pasteboard.writeShouldFail = true
        injector.captureTarget()

        let outcome = await injector.inject("逐字符兜底")

        #expect(outcome == .injectedKeystroke)
        #expect(poster.typedTexts == ["逐字符兜底"])
        #expect(poster.cmdVCount == 0)
        #expect(element == nil)
    }

    @Test func cmdVEventCreationFail_fallsThroughToKeystroke() async {
        let (_, _, _, pasteboard, poster) = makeInjector(element: nil)
        poster.cmdVResult = false
        let injector = TextInjector(system: MockAXSystem(appInfo: .init(pid: 1, bundleID: "x", chromiumFramework: false),
                                                          focused: nil),
                                    pasteboard: pasteboard, poster: poster, timing: .fast)
        injector.captureTarget()

        let outcome = await injector.inject("fallback")

        #expect(outcome == .injectedKeystroke)
        #expect(pasteboard.writeCalls == ["fallback"]) // 剪贴板写了,事件没成
        #expect(poster.typedTexts == ["fallback"])
    }

    // MARK: 前置失败(不回落,直接 failed)

    @Test func noTarget_beforeCapture_fails() async {
        let (injector, _, _, pasteboard, poster) = makeInjector()
        // 故意不调 captureTarget

        let outcome = await injector.inject("text")

        #expect(outcome == .failed(reason: "no_target"))
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)
    }

    @Test func notFrontmost_failsWithoutPasteboardWrite() async {
        let (injector, _, system, pasteboard, poster) = makeInjector(element: nil)
        system.activateResult = false
        injector.captureTarget()

        let outcome = await injector.inject("text")

        guard case .failed(let reason) = outcome else {
            Issue.record("期望 failed,实际 \(outcome)"); return
        }
        #expect(reason.hasPrefix("not_frontmost_after"))
        #expect(pasteboard.snapshotCount == 0) // 剪贴板没被碰
        #expect(poster.cmdVCount == 0)
    }

    @Test func eventAccessDenied_fails() async {
        let (injector, _, _, pasteboard, poster) = makeInjector(element: nil)
        poster.canPostEvents = false
        injector.captureTarget()

        let outcome = await injector.inject("text")

        #expect(outcome == .failed(reason: "input_access_denied"))
        #expect(pasteboard.snapshotCount == 0)
    }

    @Test func textTooLong_fails() async {
        let (injector, _, _, _, _) = makeInjector()
        injector.captureTarget()

        let outcome = await injector.inject(String(repeating: "a", count: 5_001))

        #expect(outcome == .failed(reason: "text_too_long_5001"))
    }

    // MARK: 编排细节

    @Test func pasteChannelReFocusesCapturedElement() async {
        // AX 假成功回落 paste 时,仍对捕获元素 AXPress(NemoNoise 渲染进程重聚焦)
        let (injector, element, _, _, _) = makeInjector(element: MockAXElement(value: "v"))
        element?.dropsSelectedTextWrites = true
        injector.captureTarget()

        _ = await injector.inject("t")

        #expect(element?.operations.contains("press") == true)
    }

    @Test func bookkeeping_countsInjectedUTF16() async {
        // 账目按 UTF-16 计:ab(2) + 😀(2)= 4,替换时末尾 4 个 UTF-16 全删
        let (injector, element, _, _, _) = makeInjector()
        injector.captureTarget()
        _ = await injector.inject("ab")
        _ = await injector.inject("😀")

        let outcome = await injector.replaceSinceCapture(with: "X")

        #expect(outcome == .injectedAX)
        #expect(element?.value == "X")
    }
}

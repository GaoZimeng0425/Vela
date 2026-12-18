@preconcurrency import ApplicationServices
import Testing
@testable import ComputerUse

/// axHostile 名单跳过与安全字段跳过。
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostileAndSecureTests {

    // MARK: axHostile:跳过 AX 直写,直走 ⌘V

    @Test func hostileBundleID_skipsAX_goesStraightToPaste() async {
        let (injector, element, _, pasteboard, poster) = makeInjector(
            element: MockAXElement(value: ""),
            appInfo: AXAppInfo(pid: 100, bundleID: "com.microsoft.VSCode", chromiumFramework: false))
        injector.captureTarget()

        let outcome = await injector.inject("代码")

        #expect(outcome == .injectedPaste)
        #expect(element?.operations.contains("writeSelected") == false) // AX 写没发生
        #expect(element?.operations.contains("writeValue") == false)
        #expect(pasteboard.writeCalls == ["代码"])
        #expect(poster.cmdVCount == 1)
    }

    @Test func wechatInHostileList() async {
        let (injector, element, _, _, _) = makeInjector(
            element: MockAXElement(value: ""),
            appInfo: AXAppInfo(pid: 101, bundleID: "com.tencent.xinWeChat", chromiumFramework: false))
        injector.captureTarget()
        _ = await injector.inject("消息")
        #expect(element?.operations.contains("writeSelected") == false)
    }

    @Test func electronFrameworkDetection_skipsAX_evenIfNotListed() async {
        // 未列名的 Electron app 由框架探测抓住
        let (injector, element, _, _, poster) = makeInjector(
            element: MockAXElement(value: ""),
            appInfo: AXAppInfo(pid: 102, bundleID: "some.unknown.electron.app", chromiumFramework: true))
        injector.captureTarget()

        let outcome = await injector.inject("x")

        #expect(outcome == .injectedPaste)
        #expect(element?.operations.contains("writeSelected") == false)
        #expect(poster.cmdVCount == 1)
    }

    @Test func cefFrameworkDetection_isHostile() {
        // 纯判定:名单 + chromium 框架标志
        #expect(TextInjector.isAXWriteHostile(
            AXAppInfo(pid: 1, bundleID: "notion.id", chromiumFramework: false)) == true)
        #expect(TextInjector.isAXWriteHostile(
            AXAppInfo(pid: 1, bundleID: "com.apple.Safari", chromiumFramework: false)) == false)
        #expect(TextInjector.isAXWriteHostile(
            AXAppInfo(pid: 1, bundleID: nil, chromiumFramework: true)) == true)
        #expect(TextInjector.isAXWriteHostile(
            AXAppInfo(pid: 1, bundleID: nil, chromiumFramework: false)) == false)
    }

    @Test func hostileTarget_stillReadsForReplacePlanning() async {
        // hostile 只跳过写;replaceSinceCapture 的区间规划读仍然发生。
        // paste 注入不走 mock 元素,这里手动反映「已落地」的字段状态。
        let (injector, element, _, _, poster) = makeInjector(
            element: MockAXElement(value: ""),
            appInfo: AXAppInfo(pid: 103, bundleID: "com.hnc.Discord", chromiumFramework: false))
        injector.captureTarget()
        let injectOutcome = await injector.inject("partial") // paste 通道落地
        #expect(injectOutcome == .injectedPaste)
        element?.value = "partial"

        let outcome = await injector.replaceSinceCapture(with: "final")

        #expect(outcome == .injectedPaste)
        #expect(element?.operations.contains("readValue") == true)
        #expect(element?.operations.contains("writeSelected") == false)
        #expect(poster.backspacesPosted == "partial".utf16.count) // 事件侧删除
    }

    // MARK: 安全字段:跳过并上报

    @Test func secureField_reportsSkipped_andPollutesNothing() async {
        let (injector, _, _, pasteboard, poster) = makeInjector(
            element: MockAXElement(value: "", subrole: kAXSecureTextFieldSubrole))
        injector.captureTarget()

        let outcome = await injector.inject("秘密")

        #expect(outcome == .skippedSecureField)
        #expect(pasteboard.snapshotCount == 0) // 剪贴板零污染
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.cmdVCount == 0)
        #expect(poster.typedTexts.isEmpty)
    }

    @Test func secureField_replaceSinceCapture_alsoSkips() async {
        let (injector, _, _, pasteboard, poster) = makeInjector(
            element: MockAXElement(value: "", subrole: kAXSecureTextFieldSubrole))
        injector.captureTarget()

        let outcome = await injector.replaceSinceCapture(with: "终稿")

        #expect(outcome == .skippedSecureField)
        #expect(pasteboard.writeCalls.isEmpty)
        #expect(poster.backspacesPosted == 0)
    }

    @Test func nonSecureSubrole_injectsNormally() async {
        let (injector, _, _, pasteboard, _) = makeInjector(
            element: MockAXElement(value: "", subrole: "AXTextArea"))
        injector.captureTarget()

        let outcome = await injector.inject("普通字段")

        #expect(outcome == .injectedAX)
        #expect(pasteboard.writeCalls.isEmpty)
    }
}

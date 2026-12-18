import Testing
@testable import ComputerUse

/// 票 A-2:AX 直写「读不回值」拆未验证档——写 ack 但验证拿不到值时,
/// 不再冒充已验证的 .injectedAX。
@Suite("AX 未验证档", .timeLimit(.minutes(1)))
struct AXUnverifiedTests {
    @Test("值读不到:写 ack、读回 nil → injectedAXUnverified(信任成功,不回落、不碰剪贴板)")
    func unreadableValueLandsUnverified() async {
        let (injector, element, _, pasteboard, poster) = makeInjector(element: MockAXElement(value: "旧值"))
        element?.valueReadsNil = true
        injector.captureTarget()

        let outcome = await injector.inject("新文本")

        #expect(outcome == .injectedAXUnverified)
        #expect(pasteboard.writeCalls.isEmpty)  // 未验证 ≠ 假成功:不降级回落
        #expect(poster.cmdVCount == 0)
        #expect(poster.typedTexts.isEmpty)
    }

    @Test("值读得到且变了:仍是 injectedAX(验证档)")
    func readableValueStaysVerified() async {
        let (injector, _, _, pasteboard, _) = makeInjector(element: MockAXElement(value: "旧值"))
        injector.captureTarget()

        let outcome = await injector.inject("新文本")

        #expect(outcome == .injectedAX)
        #expect(pasteboard.writeCalls.isEmpty)
    }
}

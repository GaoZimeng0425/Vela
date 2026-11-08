import Testing
import AgentCore
import TextInjector

/// InjectionOutcome → ActionEffect 映射(票 A-1)。
@Suite("InjectionOutcome 效果映射")
struct InjectionOutcomeEffectTests {
    @Test("AX 直写带读回校验(假成功已降级)→ confirmed;⌘V/逐字符无回执 → delivered")
    func happyPaths() {
        #expect(InjectionOutcome.injectedAX.actionEffect == .confirmed)
        #expect(InjectionOutcome.injectedPaste.actionEffect == .delivered)
        #expect(InjectionOutcome.injectedKeystroke.actionEffect == .delivered)
    }

    @Test("密码框跳写与预检类失败(没目标/无权限/超长)未投递 → rejected,可换法")
    func rejections() {
        #expect(InjectionOutcome.skippedSecureField.actionEffect == .rejected)
        #expect(InjectionOutcome.failed(reason: "no_target").actionEffect == .rejected)
        #expect(InjectionOutcome.failed(reason: "input_access_denied").actionEffect == .rejected)
        #expect(InjectionOutcome.failed(reason: "text_too_long_9000").actionEffect == .rejected)
    }

    @Test("通道全败可能已部分上屏 → uncertain,禁止盲重试")
    func uncertainWhenChannelsExhausted() {
        #expect(InjectionOutcome.failed(reason: "all_channels_failed").actionEffect == .uncertain)
    }
}

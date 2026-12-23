import AgentCore
import ScreenContext
import Testing

/// PressOutcome → ActionEffect 映射(票 A-1)。
@Suite("PressOutcome 效果映射", .timeLimit(.minutes(1)))
struct PressOutcomeEffectTests {
    @Test("pressed=已投递未验证(AX 无回执);uncertain=可能已入队禁盲重试;unsupported=可换法重试")
    func mapping() {
        #expect(PressOutcome.pressed.actionEffect == .delivered)
        #expect(PressOutcome.uncertain.actionEffect == .uncertain)
        #expect(PressOutcome.unsupported.actionEffect == .rejected)
    }
}

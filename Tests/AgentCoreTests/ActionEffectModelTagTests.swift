import Testing
@testable import AgentCore

/// ActionEffect.modelTag(票 A-2):重试语义说给模型听;confirmed 不烧 token。
@Suite("ActionEffect 模型标签", .timeLimit(.minutes(5)))
struct ActionEffectModelTagTests {
    @Test("confirmed 不标;其余三档标签非空且带重试指引")
    func tags() {
        #expect(ActionEffect.confirmed.modelTag == nil)
        #expect(ActionEffect.delivered.modelTag?.contains("重复会双击/双插") == true)
        #expect(ActionEffect.uncertain.modelTag?.contains("勿盲目重试") == true)
        #expect(ActionEffect.rejected.modelTag?.contains("可换法重试") == true)
    }
}

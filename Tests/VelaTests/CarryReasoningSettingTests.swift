import Foundation
import Testing
@testable import Provider
@testable import Vela

/// 模型页的「思考回传」开关(ADR-0026 第 5 节;默认开,2026-12-18 用户定)
@Suite("模型页的思考回传开关")
struct CarryReasoningSettingTests {
    @Test("默认开;与保留式思考那一项是两个键")
    func defaultOn() {
        #expect(ModelPreferences.defaultCarryReasoning)
        #expect(ModelPreferences.carryReasoningKey != ModelPreferences.preserveThinkingKey)
    }

    @Test("接线:决策模型的配置每次请求都现读设置里的思考回传——没接线时字段是默认的关,这里就对不上")
    func brainConfigFollowsSetting() {
        let config = AppEnvironment.brainConfig(apiKey: "k")
        #expect(config.carryReasoningSource != nil)
        #expect(config.carriesReasoning == ModelPreferences.carriesReasoning)
    }
}

import Foundation
import Testing
@testable import Provider
@testable import Vela

/// 模型页的「思考回传」开关(ADR-0026 第 5 节;默认开,2026-12-18 用户定)
@Suite("模型页的思考回传开关", .timeLimit(.minutes(5)))
struct CarryReasoningSettingTests {
    @Test("默认开;与保留式思考那一项是两个键")
    func defaultOn() {
        #expect(ModelPreferences.defaultCarryReasoning)
        #expect(ModelPreferences.carryReasoningKey != ModelPreferences.preserveThinkingKey)
    }

    @Test("接线:决策模型的配置每次请求都现读设置里的思考回传——没接线时字段是默认的关,写死不读设置的假接线在关着时露馅")
    func brainConfigFollowsSetting() {
        // 测试进程的默认值域与装好的应用不是同一个,这里写进去的值碰不到用户的设置;用完删掉,回到「没设置过」
        let defaults = UserDefaults.standard
        let key = ModelPreferences.carryReasoningKey
        defaults.set(false, forKey: key)
        defer { defaults.removeObject(forKey: key) }

        let config = AppEnvironment.brainConfig(apiKey: "k")
        #expect(config.carryReasoningSource != nil)
        #expect(config.carriesReasoning == false)

        defaults.set(true, forKey: key)
        #expect(config.carriesReasoning == true)
    }
}

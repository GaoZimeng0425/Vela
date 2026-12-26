import Testing
@testable import Vela

@Suite("插件参数在钥匙串里的账户名")
struct PluginConfigSlotTests {
    @Test("一格一条,显示名带插件与参数")
    func slot() {
        let slot = ConfigSecrets.Slot.plugin("slack", parameter: "app_token")
        #expect(slot.account == "plugin/slack/app_token")
        #expect(slot.label == "Vela 插件参数(slack:app_token)")
    }
}

import Foundation
import Provider
import Testing
@testable import Vela

@Suite("模型设置:保存与删除")
@MainActor
struct ModelSettingsModelTests {
    private let temp = TempDefaults()
    private let keychain = MemoryKeychain()
    private final class Applied { var configs: [ModelConfig] = [] }
    private let applied = Applied()

    private func model(environment: String? = nil) -> ModelSettingsModel {
        ModelSettingsModel(store: ModelConfigStore(defaults: temp.defaults),
                           keys: ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { environment }),
                           onApply: { [applied] in applied.configs.append($0) })
    }

    @Test("第一次保存:key 与配置一起存,第一个模型设为决策,立刻生效")
    func firstSave() throws {
        let settings = model()
        try settings.save(Fixtures.other, key: " sk-first ")
        #expect(keychain.accounts == ["model-key/https://api.example.com"])
        #expect(settings.config.decision == ModelRef(provider: "o", model: "eyes"))
        #expect(ModelConfigStore(defaults: temp.defaults).load() == .loaded(settings.config))
        #expect(applied.configs == [settings.config])
        try settings.save(Fixtures.zhipu, key: "")
        #expect(settings.config.decision?.provider == "o")
        #expect(keychain.accounts.count == 1)
    }

    @Test("key 不合法:什么都不存")
    func invalidKey() {
        let settings = model()
        #expect(throws: ModelKeyError.self) { try settings.save(Fixtures.other, key: "sk a") }
        #expect(settings.config.providers.isEmpty && keychain.accounts.isEmpty && applied.configs.isEmpty)
    }

    @Test("删掉正在用的:决策变空并提示,看图退回「一样」")
    func deleteInUse() throws {
        let settings = model()
        try settings.save(Fixtures.other, key: "sk-o")
        try settings.save(Fixtures.zhipu, key: "")
        settings.setVision(.model(ModelRef(provider: "o", model: "eyes")))
        settings.delete("o")
        #expect(settings.config.decision == nil && settings.config.vision == .same)
        #expect(settings.notice != nil)
        #expect(keychain.accounts.isEmpty)
    }

    @Test("同来源还有别的供应商在用,key 不删")
    func sharedKey() throws {
        let settings = model()
        var coding = Fixtures.zhipu
        coding.id = "c"
        coding.address = "https://open.bigmodel.cn/api/coding/paas/v4"
        try settings.save(Fixtures.zhipu, key: "sk-shared")
        try settings.save(coding, key: "")
        settings.delete("z")
        #expect(keychain.accounts.count == 1)
        settings.delete("c")
        #expect(keychain.accounts.isEmpty)
    }

    @Test("去掉正在用的模型、关掉看图模型的能看图:引用跟着清")
    func dropsDanglingReferences() throws {
        let settings = model()
        try settings.save(Fixtures.zhipu, key: "")
        try settings.save(Fixtures.other, key: "sk-o")
        settings.setVision(.model(ModelRef(provider: "o", model: "eyes")))
        var blind = Fixtures.other
        blind.models[0].seesImages = false
        try settings.save(blind, key: "")
        #expect(settings.config.vision == .same)
        var emptied = Fixtures.zhipu
        emptied.models = []
        try settings.save(emptied, key: "")
        #expect(settings.config.decision == nil && settings.notice != nil)
    }

    @Test("缺不缺 key:存过的、默认智谱有环境变量的、本机的都算不缺")
    func keyStatus() throws {
        let settings = model(environment: "sk-env")
        #expect(settings.hasKey(for: Fixtures.zhipu))
        #expect(!settings.hasKey(for: Fixtures.other))
        var local = Fixtures.other
        local.address = "http://localhost:11434/v1"
        #expect(settings.hasKey(for: local))
    }
}

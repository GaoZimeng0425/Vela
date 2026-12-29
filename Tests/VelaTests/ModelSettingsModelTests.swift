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
        #expect(keychain.accounts == ["model-key/https://api.example.com#o"])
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
        #expect(settings.notice == "原来在用的决策模型没有了,重新选一个。原来看图用的模型没有了,现在不看图。")
        #expect(keychain.accounts.isEmpty)
    }

    private var coding: ModelProvider {
        ModelProvider(id: "c", name: "智谱 Coding Plan", address: "https://open.bigmodel.cn/api/coding/paas/v4",
                      models: Fixtures.zhipu.models)
    }

    private func fresh(_ id: String) -> ModelProvider {
        ModelProvider(id: id, name: id, address: ModelEndpoint.defaultText, models: Fixtures.zhipu.models)
    }

    @Test("同来源的两个供应商各存各的 key,后存的不盖前一条;换个主机拿不到")
    func perProviderKeys() throws {
        let settings = model()
        try settings.save(fresh("z"), key: "sk-one")
        try settings.save(coding, key: "sk-two")
        let origin = "model-key/https://open.bigmodel.cn"
        #expect(keychain.accounts == [origin + "#c", origin + "#z"])
        #expect(settings.keys.resolve(.default, provider: "z").key == "sk-one")
        #expect(settings.keys.resolve(.default, provider: "c").key == "sk-two")
        settings.delete("z")
        #expect(keychain.accounts == [origin + "#c"])
    }

    @Test("搬来的供应商继续用旧条目,两个同来源的共用,最后一个不用了才删")
    func legacyShared() throws {
        try ModelKeyStore(store: keychain).save("sk-old", for: .default)
        let settings = model()
        var second = coding
        second.usesOriginKey = true
        try settings.save(Fixtures.zhipu, key: "")
        try settings.save(second, key: "")
        #expect(settings.hasKey(for: Fixtures.zhipu) && settings.hasKey(for: second))
        settings.delete("z")
        #expect(keychain.accounts == ["model-key/https://open.bigmodel.cn"])
        settings.delete("c")
        #expect(keychain.accounts.isEmpty)
    }

    @Test("旧条目还有别人在用:填的新 key 存成自己的一条,别人的不变")
    func legacySharedRekey() throws {
        try ModelKeyStore(store: keychain).save("sk-old", for: .default)
        let settings = model()
        var second = coding
        second.usesOriginKey = true
        try settings.save(Fixtures.zhipu, key: "")
        try settings.save(second, key: "sk-new")
        #expect(settings.keys.resolve(.default, provider: nil).key == "sk-old")
        #expect(settings.keys.resolve(.default, provider: "c").key == "sk-new")
        #expect(settings.config.providers.map(\.usesOriginKey) == [true, nil])
    }

    @Test("地址换了来源:旧来源那条没人用就删,不再沿用旧条目")
    func movedAddress() throws {
        try ModelKeyStore(store: keychain).save("sk-old", for: .default)
        let settings = model()
        try settings.save(Fixtures.zhipu, key: "")
        var moved = Fixtures.zhipu
        moved.address = "https://api.example.com/v1"
        try settings.save(moved, key: "sk-new")
        #expect(settings.config.providers.first?.usesOriginKey == nil)
        #expect(keychain.accounts == ["model-key/https://api.example.com#z"])
    }

    @Test("配置存不下:旧 key 不删")
    func keepsKeyWhenStoreFails() throws {
        let settings = model()
        try settings.save(Fixtures.other, key: "sk-o")
        temp.defaults.set("{坏的", forKey: ModelConfigStore.key)
        settings.delete("o")
        #expect(keychain.accounts.count == 1)
    }

    @Test("换决策模型:存下返回真;存不下返回假、说得出原因,不换上")
    func setDecisionReportsFailure() throws {
        let settings = model()
        try settings.save(Fixtures.zhipu, key: "")
        #expect(settings.setDecision(ModelRef(provider: "z", model: "text")))
        temp.defaults.set("{坏的", forKey: ModelConfigStore.key)
        #expect(!settings.setDecision(ModelRef(provider: "z", model: "flash")))
        #expect(settings.config.decision?.model == "text" && settings.problem != nil)
    }

    @Test("另存读坏的内容时同时存一份空配置,下次启动不再从旧键搬")
    func discardBroken() {
        temp.defaults.set("glm-old", forKey: ModelPreferences.brainKey)
        temp.defaults.set("{坏的", forKey: ModelConfigStore.key)
        model().discardBroken()
        #expect(applied.configs == [ModelConfig()])
        let store = ModelConfigStore(defaults: temp.defaults)
        #expect(store.load() == .loaded(ModelConfig()))
        #expect(temp.defaults.string(forKey: ModelConfigStore.brokenKey) == "{坏的")
        #expect(ModelConfigError.broken.errorDescription?.contains(ModelConfigStore.key) == false)
    }

    @Test("看图菜单:决策模型看不了图就不列「一样」,选中值落在「不看图」上;看图模型没了要说一声")
    func visionMenu() throws {
        let settings = model()
        try settings.save(Fixtures.zhipu, key: "")
        try settings.save(Fixtures.other, key: "sk-o")
        #expect(settings.offersSameVision && settings.visionSelection == .same)
        settings.setDecision(ModelRef(provider: "z", model: "text"))
        #expect(!settings.offersSameVision && settings.visionSelection == .off)
        settings.setVision(.model(ModelRef(provider: "o", model: "eyes")))
        #expect(settings.visionSelection == .model(ModelRef(provider: "o", model: "eyes")))
        settings.delete("o")
        #expect(settings.notice?.contains("看图") == true)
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
        var local = Fixtures.other
        local.id = "l"
        local.address = "http://localhost:11434/v1"
        for provider in [Fixtures.zhipu, Fixtures.other, local] { try settings.save(provider, key: "") }
        #expect(settings.hasKey(for: Fixtures.zhipu))
        #expect(!settings.hasKey(for: Fixtures.other))
        #expect(settings.hasKey(for: local))
    }
}

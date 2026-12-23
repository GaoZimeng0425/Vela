import Foundation
import Provider
import Testing
@testable import Vela

@Suite("模型配置的存取与从旧设置搬家")
struct ModelConfigStoreTests {
    private let temp = TempDefaults()
    private var store: ModelConfigStore { ModelConfigStore(defaults: temp.defaults) }

    private func legacy(_ values: [String: Any]) {
        values.forEach { temp.defaults.set($1, forKey: $0) }
    }

    @Test("存进去原样读出来")
    func roundTrip() throws {
        try store.save(Fixtures.config(vision: Fixtures.eyes))
        #expect(store.load() == .loaded(Fixtures.config(vision: Fixtures.eyes)))
    }

    @Test("存下的 JSON 里没有标记:当作不带")
    func markerDefaultsOff() throws {
        temp.defaults.set(#"{"providers":[{"id":"a","name":"a","address":"https://a.example.com/v1","models":[]}],"vision":{"same":{}}}"#,
                          forKey: ModelConfigStore.key)
        guard case .loaded(let config) = store.load() else {
            Issue.record("应当读得出")
            return
        }
        #expect(config.providers.first?.usesOriginKey == nil)
        #expect(config.providers.first?.keyID == "a")
    }

    @Test("读坏了:报给用户、不覆盖原文;明确丢弃时先另存")
    func broken() throws {
        temp.defaults.set("{坏的", forKey: ModelConfigStore.key)
        #expect(store.load() == .broken)
        #expect(throws: ModelConfigError.self) { try store.save(ModelConfig()) }
        let started = store.loadAtLaunch(hasDefaultKey: true)
        #expect(started.config == ModelConfig())
        #expect(started.problem != nil)
        #expect(temp.defaults.string(forKey: ModelConfigStore.key) == "{坏的")
        store.discardBroken()
        #expect(temp.defaults.string(forKey: ModelConfigStore.brokenKey) == "{坏的")
        #expect(store.load() == .loaded(ModelConfig()))
    }

    @Test("现有用户的配置原样搬过来,旧键保留")
    func migrateCurrentUser() throws {
        legacy([ModelPreferences.endpointKey: "https://open.bigmodel.cn/api/coding/paas/v4",
                ModelPreferences.brainKey: "glm-5.3-flash", ModelPreferences.contextWindowKey: 1_000_000,
                ModelPreferences.maxOutputTokensKey: 32_768])
        let config = store.loadAtLaunch(hasDefaultKey: true).config
        let provider = try #require(config.providers.first)
        #expect(config.providers.count == 1)
        #expect(provider.usesOriginKey == true)
        #expect(provider.name == "智谱 Coding Plan")
        #expect(provider.address == "https://open.bigmodel.cn/api/coding/paas/v4")
        #expect(provider.models == [ModelEntry(id: "glm-5.3-flash", seesImages: true,
                                               contextWindow: 1_000_000, maxOutputTokens: 32_768)])
        #expect(config.decision == ModelRef(provider: provider.id, model: "glm-5.3-flash"))
        #expect(config.vision == .same)
        #expect(temp.defaults.string(forKey: ModelPreferences.brainKey) == "glm-5.3-flash")
        #expect(store.load() == .loaded(config))
    }

    @Test("单独的视觉模型与它的地址搬对")
    func migrateSeparateVision() throws {
        legacy([ModelPreferences.brainKey: "glm-5.3", ModelPreferences.visionKey: "see-model",
                ModelPreferences.visionEndpointKey: "https://v.example.com/v1", ModelPreferences.maxOutputTokensKey: 4_096])
        let config = try #require(ModelMigration.config(from: temp.defaults, hasDefaultKey: false))
        #expect(config.providers.map(\.name) == ["智谱", "v.example.com"])
        #expect(config.providers[0].models.map(\.seesImages) == [false])
        let eye = ModelRef(provider: config.providers[1].id, model: "see-model")
        #expect(config.vision == .model(eye))
        #expect(config.entry(eye)?.model.seesImages == true)
        #expect(config.entry(eye)?.model.maxOutputTokens == 4_096)
    }

    @Test("单独视觉模型同一地址:放在同一个供应商下")
    func migrateSameAddressVision() throws {
        legacy([ModelPreferences.brainKey: "glm-5.3"])
        let config = try #require(ModelMigration.config(from: temp.defaults, hasDefaultKey: false))
        #expect(config.providers.count == 1)
        #expect(config.providers[0].models.map(\.id) == ["glm-5.3", "glm-5.3-flash"])
        #expect(config.vision == .model(ModelRef(provider: config.providers[0].id, model: "glm-5.3-flash")))
    }

    @Test("多模态关着:不看图")
    func migrateOff() throws {
        legacy([ModelPreferences.brainKey: "glm-5.3", ModelPreferences.multimodalKey: false])
        #expect(ModelMigration.config(from: temp.defaults, hasDefaultKey: false)?.vision == .off)
    }

    @Test("没有旧设置:有默认来源的 key 就按默认配上,什么都没有是空的、不落盘")
    func migrateNothing() throws {
        #expect(store.loadAtLaunch(hasDefaultKey: false).config == ModelConfig())
        #expect(store.load() == .absent)
        let config = store.loadAtLaunch(hasDefaultKey: true).config
        #expect(config.providers.first?.name == "智谱")
        #expect(config.decision?.model == ModelPreferences.defaultBrain)
    }
}

import Foundation
import Testing
import Provider
@testable import Vela

@Suite("模型装配:用哪个地址、key、名字")
struct ModelPlanTests {
    private func choices(brainURL: String = "", visionURL: String = "", sees: Bool, multimodal: Bool = true) -> ModelChoices {
        ModelChoices(brainEndpointText: brainURL, visionEndpointText: visionURL, brainModel: "brain",
                     visionModel: "eyes", brainSeesImages: sees, multimodal: multimodal)
    }

    private func plan(_ choices: ModelChoices, keys: [String: String] = [:], environment: String? = "sk-z") throws -> ModelPlan {
        let keychain = MemoryKeychain()
        let store = ModelKeyStore(store: keychain)
        for (url, key) in keys { try store.save(key, for: try ModelEndpoint.parse(url).get()) }
        return ModelPlan(choices: choices, keys: ModelKeyResolver(keys: store, takeEnvironmentKey: { environment }))
    }

    @Test("能看图:带图请求发给决策模型,look 用决策模型的地址、key、名字")
    func brainSees() throws {
        let plan = try plan(choices(sees: true, multimodal: false))
        let brain = ModelTarget(endpoint: .default, key: "sk-z", model: "brain")
        #expect(plan.brain == brain)
        #expect(plan.imageRoute == .brain)
        #expect(plan.look == .target(brain))
    }

    @Test("不能看图、多模态开:单独的视觉模型;地址留空与决策相同,共用 key")
    func separateVision() throws {
        let plan = try plan(choices(sees: false))
        let eyes = ModelTarget(endpoint: .default, key: "sk-z", model: "eyes")
        #expect(plan.imageRoute == .vision(eyes))
        #expect(plan.look == .target(eyes))
    }

    @Test("视觉地址单独填:用它那个来源的 key,不借决策模型的")
    func visionOwnEndpoint() throws {
        let url = "https://v.example.com/v1"
        let withKey = try plan(choices(visionURL: url, sees: false), keys: [url: "sk-v"])
        let eyes = ModelTarget(endpoint: try ModelEndpoint.parse(url).get(), key: "sk-v", model: "eyes")
        #expect(withKey.look == .target(eyes))
        let without = try plan(choices(visionURL: url, sees: false))
        #expect(without.imageRoute == .none)
        #expect(without.look == .unconfigured)
    }

    @Test("不能看图、多模态关:图不发,look 不装")
    func noVision() throws {
        let plan = try plan(choices(sees: false, multimodal: false))
        #expect(plan.imageRoute == .none)
        #expect(plan.look == .off)
    }

    @Test("换了决策地址:默认智谱的 key 不跟过去")
    func noKeyForOtherHost() throws {
        let plan = try plan(choices(brainURL: "https://api.example.com/v1", sees: true))
        #expect(plan.brain == nil)
        #expect(plan.look == .off)
    }

    @Test("地址非法:不退回默认主机,报一句")
    func invalidEndpoint() throws {
        let brain = try plan(choices(brainURL: "http://api.example.com", sees: true))
        #expect(brain.brain == nil)
        #expect(!brain.problems.isEmpty)
        let vision = try plan(choices(visionURL: "nonsense", sees: false))
        #expect(vision.imageRoute == .none)
        #expect(!vision.problems.isEmpty)
    }

    @Test("能看图的默认值 = 多模态开着且两个模型名相同", arguments: [
        (true, "glm-5.3-flash", "glm-5.3-flash", true),
        (true, "glm-5.3", "glm-5.3-flash", false),
        (false, "glm-5.3-flash", "glm-5.3-flash", false),
    ])
    func defaultSees(multimodal: Bool, brain: String, vision: String, expected: Bool) {
        #expect(ModelPreferences.defaultBrainSeesImages(multimodal: multimodal, brain: brain, vision: vision) == expected)
    }

    @Test("决策模型配置带上地址与名字;装出来的视觉模型只在要 look 时给")
    func assembly() throws {
        let endpoint = try ModelEndpoint.parse("https://api.example.com/v1").get()
        let config = AppEnvironment.brainConfig(apiKey: "k", endpoint: endpoint, model: "m")
        #expect(config.baseURL == endpoint.requestURL)
        #expect(config.model == "m")
        #expect(try plan(choices(sees: false, multimodal: false)).models().vision == nil)
        #expect(try plan(choices(sees: true)).models().vision != nil)
    }
}

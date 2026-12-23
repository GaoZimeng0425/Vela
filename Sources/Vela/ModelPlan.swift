import AgentCore
import Foundation
import Provider

extension String {
    /// 接口地址留空 = 默认智谱地址
    var orDefaultEndpoint: String {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ModelEndpoint.defaultText : self
    }
}

/// 设置里关于模型的选择(启动时读一次)
struct ModelChoices {
    let brainEndpointText: String
    let visionEndpointText: String
    let brainModel: String
    /// 用户填的原文,可以为空
    let visionModel: String
    let brainSeesImages: Bool
    let multimodal: Bool

    static var current: ModelChoices {
        ModelChoices(brainEndpointText: ModelPreferences.endpointText,
                     visionEndpointText: ModelPreferences.visionEndpointText,
                     brainModel: ModelPreferences.brainModel, visionModel: ModelPreferences.storedVisionModel,
                     brainSeesImages: ModelPreferences.brainSeesImages, multimodal: ModelPreferences.multimodal)
    }
}

/// 发请求要的三样:地址、key、模型名
struct ModelTarget: Equatable {
    let endpoint: ModelEndpoint
    let key: String
    let model: String
}

/// 按设置与 key 定下每类请求发给谁;`models()` 据此建客户端
struct ModelPlan {
    /// 带图的决策请求发给谁
    enum ImageRoute: Equatable {
        case brain
        case vision(ModelTarget)
        /// 没有能看图的模型:去掉图
        case none
    }

    /// look / read_image 用什么
    enum Look: Equatable {
        /// 不装这两个工具
        case off
        /// 装,但一用就报没配 key
        case unconfigured
        case target(ModelTarget)
    }

    /// nil = 决策模型没配好(地址非法或没有 key)
    private(set) var brain: ModelTarget?
    private(set) var imageRoute: ImageRoute = .none
    private(set) var look: Look = .off
    /// 要告诉用户的事:地址非法、钥匙串读失败
    private(set) var problems: [String] = []

    /// 用到的 key(让换密钥那一层盯着)
    var keys: [String] {
        var targets = [brain].compactMap { $0 }
        if case .vision(let target) = imageRoute { targets.append(target) }
        if case .target(let target) = look { targets.append(target) }
        return targets.map(\.key)
    }

    init(choices: ModelChoices, keys: ModelKeyResolver) {
        guard let brainEndpoint = endpoint(choices.brainEndpointText.orDefaultEndpoint, "决策模型") else { return }
        guard let brainKey = key(for: brainEndpoint, keys) else { return }
        let brain = ModelTarget(endpoint: brainEndpoint, key: brainKey, model: choices.brainModel)
        self.brain = brain
        if choices.brainSeesImages {
            imageRoute = .brain
            look = .target(brain)
        } else if choices.multimodal {
            planVision(choices, brain: brain, keys: keys)
        }
    }

    private mutating func planVision(_ choices: ModelChoices, brain: ModelTarget, keys: ModelKeyResolver) {
        guard let model = ModelPreferences.effectiveVisionModel(
            stored: choices.visionModel, visionEndpointText: choices.visionEndpointText,
            brainEndpoint: brain.endpoint) else { return }
        look = .unconfigured
        let text = choices.visionEndpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let visionEndpoint = text.isEmpty ? brain.endpoint : endpoint(text, "视觉模型") else { return }
        let found = visionEndpoint.origin == brain.endpoint.origin ? brain.key : key(for: visionEndpoint, keys)
        guard let visionKey = found else { return }
        let target = ModelTarget(endpoint: visionEndpoint, key: visionKey, model: model)
        imageRoute = .vision(target)
        look = .target(target)
    }

    private mutating func endpoint(_ text: String, _ role: String) -> ModelEndpoint? {
        switch ModelEndpoint.parse(text) {
        case .success(let endpoint): return endpoint
        case .failure(let problem):
            problems.append("\(role)的接口地址没法用:\(problem.description)")
            return nil
        }
    }

    private mutating func key(for endpoint: ModelEndpoint, _ keys: ModelKeyResolver) -> String? {
        let resolved = keys.resolve(endpoint)
        if let problem = resolved.problem { problems.append(problem) }
        return resolved.key
    }

    /// 决策模型与看图模型的客户端。思考强度等决策配置在带图请求换模型时照带,地址、key、名字换成视觉的。
    /// `transport` 是单测用的注入点:核对实际发出的地址、key、模型名。
    /// `wrapping` 套在每个真会发请求的客户端外面(应用里是换掉密钥的 `MaskingModel`);不给默认值,免得哪处漏套
    func models(transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
                wrapping: (any LanguageModel) -> any LanguageModel)
        -> (brain: any LanguageModel, vision: (any LanguageModel)?) {
        guard let brain else { return (UnconfiguredModel(), nil) }
        let text = wrapping(Self.decisionClient(brain, transport))
        let image: (any LanguageModel)?
        switch imageRoute {
        case .brain: image = text
        case .vision(let target): image = wrapping(Self.decisionClient(target, transport))
        case .none: image = nil
        }
        let vision: (any LanguageModel)?
        switch look {
        case .off: vision = nil
        case .unconfigured: vision = UnconfiguredModel()
        case .target(let target): vision = wrapping(Self.lookClient(target, transport))
        }
        return (ImageRoutingModel(text: text, image: image), vision)
    }

    private static func decisionClient(_ target: ModelTarget,
                                       _ transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        let config = AppEnvironment.brainConfig(apiKey: target.key, endpoint: target.endpoint, model: target.model)
        return OpenAICompatibleClient(config: config, transport: transport)
    }

    /// look / read_image 是一问一答:不带思考强度与思考回传
    private static func lookClient(_ target: ModelTarget,
                                   _ transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        var config = OpenAICompatibleClient.Config(apiKey: target.key, baseURL: target.endpoint.requestURL)
        config.model = target.model
        config.maxTokens = ModelPreferences.maxOutputTokens
        return OpenAICompatibleClient(config: config, transport: transport)
    }
}

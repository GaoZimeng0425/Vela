import AgentCore
import Foundation
import Provider

/// 发请求要的:地址、key、模型名、单次输出上限
struct ModelTarget: Equatable {
    let endpoint: ModelEndpoint
    /// 本机服务没存 key 时是空串
    let key: String
    let model: String
    var maxOutputTokens = ModelPreferences.defaultMaxOutputTokens

    /// 有 Anthropic 格式的接口就走它:工具能中途加载,缓存不断(ADR-0026 第 23 节)
    var messagesURL: URL? { endpoint.messagesURL(model: model) }
}

/// 按配置与 key 定下每类请求发给谁;`models()` 据此建客户端。全应用只有这里建模型客户端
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

    /// nil = 决策模型没配好(没选、地址非法或没有 key)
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
        return targets.map(\.key).filter { !$0.isEmpty }
    }

    init(config: ModelConfig, keys: ModelKeyResolver) {
        guard let decision = config.decision, let chosen = config.entry(decision),
              let brain = target(chosen.provider, chosen.model, keys) else { return }
        self.brain = brain
        switch config.vision {
        case .off: break
        case .same:
            guard chosen.model.seesImages else { return }
            imageRoute = .brain
            look = .target(brain)
        case .model(let ref):
            guard let eyes = config.entry(ref), eyes.model.seesImages else { return }
            look = .unconfigured
            guard let target = target(eyes.provider, eyes.model, keys) else { return }
            imageRoute = ref == decision ? .brain : .vision(target)
            look = .target(target)
        }
    }

    private mutating func target(_ provider: ModelProvider, _ model: ModelEntry, _ keys: ModelKeyResolver) -> ModelTarget? {
        let endpoint: ModelEndpoint
        switch ModelEndpoint.parse(provider.address) {
        case .success(let parsed): endpoint = parsed
        case .failure(let problem):
            report("供应商「\(provider.name)」的地址没法用:\(problem.description)")
            return nil
        }
        let resolved = keys.resolve(endpoint, provider: provider.keyID)
        if let problem = resolved.problem { report(problem) }
        // 本机服务一般不校验 key,没有也照发
        guard let key = resolved.key ?? (endpoint.isLoopback ? "" : nil) else { return nil }
        return ModelTarget(endpoint: endpoint, key: key, model: model.id, maxOutputTokens: model.maxOutputTokens)
    }

    private mutating func report(_ problem: String) {
        if !problems.contains(problem) { problems.append(problem) }
    }

    /// 决策模型与看图模型的客户端。思考强度等决策配置在带图请求换模型时照带,地址、key、名字换成视觉的。
    /// `transport` 是单测用的注入点:核对实际发出的地址、key、模型名。
    /// `wrapping` 套在每个真会发请求的客户端外面(应用里是换掉密钥的 `MaskingModel`);不给默认值,免得哪处漏套
    /// `effort`:这个 agent 固定的思考强度(ADR-0047);nil = 每次请求读全局那一项
    func models(transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
                effort: String? = nil, wrapping: (any LanguageModel) -> any LanguageModel)
        -> (brain: any LanguageModel, vision: (any LanguageModel)?) {
        guard let brain else { return (UnconfiguredModel(), nil) }
        let text = wrapping(Self.decisionClient(brain, effort: effort, transport))
        let image: (any LanguageModel)?
        switch imageRoute {
        case .brain: image = text
        case .vision(let target): image = wrapping(Self.decisionClient(target, effort: effort, transport))
        case .none: image = nil
        }
        let vision: (any LanguageModel)?
        switch look {
        case .off: vision = nil
        case .unconfigured: vision = UnconfiguredModel()
        case .target(let target): vision = wrapping(Self.lookClient(target, transport))
        }
        // 决策模型自己能看图:不套分流,否则「更早的图去掉」会让它追问时看不到刚才那张
        if imageRoute == .brain { return (text, vision) }
        return (ImageRoutingModel(text: text, image: image), vision)
    }

    private static func decisionClient(_ target: ModelTarget, effort: String?,
                                       _ transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        var config = AppEnvironment.brainConfig(apiKey: target.key, endpoint: target.endpoint, model: target.model,
                                                maxOutputTokens: target.maxOutputTokens)
        if let effort { config.reasoningEffortSource = { effort } }
        if let url = target.messagesURL {
            config.baseURL = url
            config.wire = .messages
        }
        return OpenAICompatibleClient(config: config, transport: transport)
    }

    /// look / read_image 是一问一答:不带思考强度与思考回传
    private static func lookClient(_ target: ModelTarget,
                                   _ transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        var config = OpenAICompatibleClient.Config(apiKey: target.key, baseURL: target.endpoint.requestURL)
        config.model = target.model
        config.maxTokens = target.maxOutputTokens
        return OpenAICompatibleClient(config: config, transport: transport)
    }

    /// 设置页「测试」用的客户端:发的是固定的一句话与一张空白小图,没有用户的文字,不用套换密钥那层。
    /// 输出给得很小;思考强度给最低(只有智谱收),不让思考拖时间
    static func probeClient(_ target: ModelTarget,
                            transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        var config = OpenAICompatibleClient.Config(apiKey: target.key, baseURL: target.endpoint.requestURL)
        config.model = target.model
        config.maxTokens = 64
        config.reasoningEffort = "low"
        config.timeout = 30
        return OpenAICompatibleClient(config: config, transport: transport)
    }
}

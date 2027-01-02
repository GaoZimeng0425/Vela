import AgentCore
import Foundation
import Provider
import Session
import SessionCore

/// 现在在用的模型(ADR-0041):对外是两个固定的转发对象,设置改了换掉里面的客户端,下一次请求就用新的
final class ModelRuntime: @unchecked Sendable {
    private struct State {
        var config: ModelConfig
        var brain: any LanguageModel
        var vision: (any LanguageModel)?
        var seesImages: Bool
        var loadsToolsOnDemand: Bool
        var decisionModelName: String?
        var contextWindow: Int
        var problems: [String]
    }

    private let lock = NSLock()
    private var state: State
    /// 按 agent 配的模型建好的那几份(ADR-0047),换设置时清掉
    private var chosen: [AgentModelChoice: State] = [:]
    /// 主 Agent 的 `main.json` 写的;`picked` 是对话里临时改的,盖在它上面(ADR-0047 第 4 条)
    private var main = AgentModelChoice()
    private var picked = AgentModelChoice()
    private var effortWatch: NSObjectProtocol?
    private let keys: ModelKeyResolver
    private let transport: OpenAICompatibleClient.Transporting
    private let watch: @Sendable (String) -> Void
    private let wrapping: @Sendable (any LanguageModel) -> any LanguageModel

    /// `watch`:让换密钥那层盯着这条 key;`wrapping`:套在每个真会发请求的客户端外面
    init(config: ModelConfig, keys: ModelKeyResolver,
         transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
         watch: @escaping @Sendable (String) -> Void,
         wrapping: @escaping @Sendable (any LanguageModel) -> any LanguageModel) {
        self.keys = keys
        self.transport = transport
        self.watch = watch
        self.wrapping = wrapping
        state = Self.build(config, keys: keys, transport: transport, watch: watch, wrapping: wrapping)
    }

    /// 换上新配置,返回要告诉用户的事
    @discardableResult
    func apply(_ config: ModelConfig) -> [String] {
        let next = Self.build(config, keys: keys, transport: transport, watch: watch, wrapping: wrapping)
        lock.withLock {
            state = next
            chosen = [:]
        }
        return next.problems
    }

    var brain: any LanguageModel { SwitchingModel { [self] in current.brain } }
    var vision: any LanguageModel { SwitchingModel { [self] in current.vision ?? UnconfiguredModel() } }
    var hasVision: Bool { current.vision != nil }
    /// 用户附的图有没有地方看:决策模型自己能看,或另配了看图模型
    var seesImages: Bool { current.seesImages }
    /// 换上的那份设置
    var config: ModelConfig { current.config }
    var decisionModelName: String? { current.decisionModelName }
    /// look / read_image 用的那个
    var visionModelName: String? {
        switch config.vision {
        case .off: nil
        case .same: decisionModelName
        case .model(let ref): config.entry(ref)?.model.id
        }
    }

    var contextWindow: Int { current.contextWindow }
    var problems: [String] { current.problems }

    private var current: State { lock.withLock { state } }

    /// 主 Agent 现在用的模型:配置换了由组装根改;换了内容,对话里临时改的就作废
    var mainChoice: AgentModelChoice {
        get { lock.withLock { AgentModelChoice(model: picked.model ?? main.model, effort: picked.effort ?? main.effort) } }
        set {
            let changed = lock.withLock {
                guard newValue != main else { return false }
                (main, picked) = (newValue, AgentModelChoice())
                return true
            }
            if changed { announceMainChoice() }
        }
    }

    /// `main.json` 写了 model 时,对话里选的模型只盖住它、不动全局;返回 false = 没写,照旧改全局那一项
    func overrideMainModel(_ ref: ModelRef) -> Bool {
        let overridden = lock.withLock {
            guard main.model != nil, let provider = state.config.providers.first(where: { $0.id == ref.provider }) else { return false }
            picked.model = "\(provider.name)/\(ref.model)"
            return true
        }
        if overridden { announceMainChoice() }
        return overridden
    }

    /// 对话里改思考强度(/effort、输入框、手机):`main.json` 写了 effort 的临时盖住它
    func followEffortChoices(in defaults: UserDefaults) {
        effortWatch = NotificationCenter.default.addObserver(
            forName: ModelPreferences.effortChosen, object: defaults, queue: nil) { [weak self] note in
                guard let self, let level = note.userInfo?["level"] as? String else { return }
                let overridden = lock.withLock {
                    guard main.effort != nil else { return false }
                    picked.effort = level
                    return true
                }
                if overridden { announceMainChoice() }
            }
    }

    deinit {
        if let effortWatch { NotificationCenter.default.removeObserver(effortWatch) }
    }

    static let mainChoiceChanged = Notification.Name("vela.mainModelChoiceChanged")

    private func announceMainChoice() {
        NotificationCenter.default.post(name: Self.mainChoiceChanged, object: self)
    }

    /// 某个 agent 用的模型:每次请求按当时的设置与它的配置取。没配的就是全局那个;指了却用不了的,请求直接报错
    func model(for choice: @escaping @Sendable () -> AgentModelChoice) -> any LanguageModel {
        SwitchingModel { [self] in resolved(choice()).brain }
    }

    func modelName(for choice: AgentModelChoice) -> String? { resolved(choice).decisionModelName }
    func contextWindow(for choice: AgentModelChoice) -> Int { resolved(choice).contextWindow }
    func seesImages(for choice: AgentModelChoice) -> Bool { resolved(choice).seesImages }
    /// 这个 agent 现用的接口支不支持对话中途加载工具
    func loadsToolsOnDemand(for choice: AgentModelChoice) -> Bool { resolved(choice).loadsToolsOnDemand }

    /// 配置里写了、现在用不了的模型(`文件名:原因`)
    func problems(for profiles: [AgentProfile]) -> [String] {
        let config = config
        return profiles.compactMap { profile in
            guard let reference = profile.model, let reason = unusable(reference, in: config) else { return nil }
            return "\(profile.id).json:\(reason.description)"
        }
    }

    private func unusable(_ reference: String, in config: ModelConfig) -> ModelChoiceUnusable? {
        if case .failure(let problem) = config.resolve(reference: reference) { return ModelChoiceUnusable(description: problem.message) }
        guard ModelPlan(config: config.choosing(reference), keys: keys).brain == nil else { return nil }
        return ModelChoiceUnusable(description: "模型「\(reference)」的供应商没填密钥或地址不对\(ModelChoiceUnusable.consequence)")
    }

    private func resolved(_ choice: AgentModelChoice) -> State {
        let (global, cached) = lock.withLock { (state, chosen[choice]) }
        if choice.isGlobal { return global }
        if let cached { return cached }
        let config = global.config.choosing(choice.model)
        var built = Self.build(config, effort: choice.effort, keys: keys, transport: transport, watch: watch, wrapping: wrapping)
        if let reference = choice.model, let reason = unusable(reference, in: global.config) {
            built.brain = BlockedModel(reason: reason)
            built.vision = nil
            built.decisionModelName = reference
        }
        lock.withLock { if state.config == global.config { chosen[choice] = built } }
        return built
    }

    private static func build(_ config: ModelConfig, effort: String? = nil, keys: ModelKeyResolver,
                              transport: @escaping OpenAICompatibleClient.Transporting,
                              watch: @Sendable (String) -> Void,
                              wrapping: (any LanguageModel) -> any LanguageModel) -> State {
        let plan = ModelPlan(config: config, keys: keys)
        // 配过的供应商的 key 都盯上,不只在用的:先盯再换上
        let stored = config.providers.compactMap { provider in
            provider.endpoint.flatMap { keys.resolve($0, provider: provider.keyID).key }
        }
        (stored + plan.keys).filter { !$0.isEmpty }.forEach(watch)
        let models = plan.models(transport: transport, effort: effort, wrapping: wrapping)
        let decision = config.decision.flatMap(config.entry)?.model
        return State(config: config, brain: models.brain, vision: models.vision, seesImages: plan.imageRoute != .none,
                     loadsToolsOnDemand: plan.brain?.messagesURL != nil,
                     decisionModelName: decision?.id,
                     contextWindow: decision?.contextWindow ?? ModelPreferences.defaultContextWindow,
                     problems: plan.problems)
    }
}

extension ModelRuntime {
    /// 压缩器给哪一类 Agent 用
    enum CompactionRole: Sendable {
        case main, worker
    }

    /// 步边界记账 + 压缩(ADR-0024 4.8),两类 Agent 同一个做法:估算达到窗口 80% 时先把超长工具结果换成短版,仍超就调模型做摘要。
    /// 干活 Agent 多一条:开头那条任务说明原样留着
    /// 窗口与摘要用的模型按这个 agent 自己的算
    func compactor(for role: CompactionRole,
                   choice: @escaping @Sendable () -> AgentModelChoice = { AgentModelChoice() }) -> LiveCompactor {
        LiveCompactor { [self] in
            let choice = choice()
            return SummaryCompaction(
                slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: contextWindow(for: choice))),
                model: model { choice }, modelName: modelName(for: choice), openingKept: role == .worker ? 1 : 0)
        }
    }
}

/// 每次请求现取当时的模型;拿到流之后就与后来的切换无关
private struct SwitchingModel: LanguageModel {
    let current: @Sendable () -> any LanguageModel

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        current().stream(request)
    }
}

/// 每做完一次请求报一次用量(接口没回报的报 nil)。给用量进不了会话记录的请求用
struct MeteredModel: LanguageModel {
    let inner: any LanguageModel
    let record: @Sendable (AgentCore.TokenUsage?) -> Void

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var usage: AgentCore.TokenUsage?
                    for try await event in inner.stream(request) {
                        if case .usage(let reported) = event { usage = reported }
                        if case .done = event { record(usage) }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 窗口跟着模型变:每次压缩按当时的配置现建压缩器(压缩器本身不带状态,退避从日志里算)
struct LiveCompactor: Compacting {
    let make: @Sendable () -> any Compacting

    func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        await make().compact(session, turn: turn, envelope: envelope, reason: reason)
    }
}

/// 没有能看图的模型时,目录里不出现看图的两个工具
struct VisionGatedTools: ToolExecuting {
    let inner: any ToolExecuting
    let hasVision: @Sendable () -> Bool
    /// 名字同 `LookTool` / `ReadImageTool`
    private static let names: Set<String> = ["look", "read_image"]

    var specs: [ToolSpec] { hasVision() ? inner.specs : inner.specs.filter { !Self.names.contains($0.name) } }

    func prepare() async { await inner.prepare() }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard hasVision() || !Self.names.contains(call.name) else {
            return .failure("现在没有能看图的模型,\(call.name) 用不了")
        }
        return try await inner.execute(call)
    }
}

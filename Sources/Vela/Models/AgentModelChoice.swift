import Session

/// 一个 agent 要用的模型与思考强度(ADR-0047);nil = 沿用全局
struct AgentModelChoice: Hashable, Sendable {
    /// `供应商名/模型名`,或只写模型名(全部供应商里唯一同名)
    var model: String?
    var effort: String?

    init(model: String? = nil, effort: String? = nil) {
        self.model = model
        self.effort = effort
    }

    init(_ profile: AgentProfile) {
        self.init(model: profile.model, effort: profile.effort)
    }

    var isGlobal: Bool { model == nil && effort == nil }
}

extension ModelConfig {
    enum ReferenceProblem: Error, Equatable {
        case unknown(String)
        case ambiguous(String)

        var message: String {
            switch self {
            case .unknown(let text): "模型「\(text)」找不到,退回全局决策模型"
            case .ambiguous(let text): "模型「\(text)」不止一家供应商有,写成 供应商名/模型名;现在退回全局决策模型"
            }
        }
    }

    /// 引用的写法 → 指向的模型。模型名自己也可能带 `/`,所以先按「供应商名/」认,认不出再当整个模型名找
    func resolve(reference text: String) -> Result<ModelRef, ReferenceProblem> {
        let named = providers.flatMap { provider in
            provider.models.filter { "\(provider.name)/\($0.id)" == text }.map { ModelRef(provider: provider.id, model: $0.id) }
        }
        let found = named.isEmpty
            ? providers.flatMap { provider in
                provider.models.filter { $0.id == text }.map { ModelRef(provider: provider.id, model: $0.id) }
            }
            : named
        guard let first = found.first else { return .failure(.unknown(text)) }
        return found.count == 1 ? .success(first) : .failure(.ambiguous(text))
    }

    /// 能引用的全部写法(设置页的下拉)
    var references: [String] {
        providers.flatMap { provider in provider.models.map { "\(provider.name)/\($0.id)" } }
    }

    /// 决策模型换成这个 agent 指的那个;引用认不出原样返回。看图「同决策模型」的,换上的模型看不了图时仍用全局那个看
    func choosing(_ reference: String?) -> ModelConfig {
        guard let reference, case .success(let ref) = resolve(reference: reference) else { return self }
        var chosen = self
        chosen.decision = ref
        if vision == .same, entry(ref)?.model.seesImages != true, let decision { chosen.vision = .model(decision) }
        return chosen
    }

    /// 选了这个引用(nil = 全局)时思考强度有没有用:只有智谱认
    func supportsEffort(_ reference: String?) -> Bool {
        choosing(reference).decisionUsesZhipu
    }
}

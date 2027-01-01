import Foundation
import Provider

/// 供应商下的一个模型
struct ModelEntry: Codable, Equatable, Identifiable, Sendable {
    /// 模型名(发给接口的 `model`)
    var id: String
    var seesImages: Bool
    var contextWindow: Int
    var maxOutputTokens: Int
}

/// 一个供应商:接口地址与要用的模型。key 不在这里,按「地址来源 + 供应商」存钥匙串
struct ModelProvider: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    /// 用户填的地址原文
    var address: String
    var models: [ModelEntry]
    /// true = 搬家来的,继续用按来源存的旧条目;没存过这一项就是 false
    var usesOriginKey: Bool?

    /// key 条目里带的供应商 id(nil = 旧条目)
    var keyID: String? { usesOriginKey == true ? nil : id }
    var keyAccount: String? { endpoint.map { ModelKeyStore.account(for: $0, provider: keyID) } }

    var endpoint: ModelEndpoint? { try? ModelEndpoint.parse(address).get() }
}

/// 指向某个供应商的某个模型
struct ModelRef: Codable, Hashable, Sendable {
    var provider: String
    var model: String
}

/// 看图用谁
enum VisionChoice: Codable, Hashable, Sendable {
    /// 和决策模型一样(它看不了图就等于不看)
    case same
    case off
    case model(ModelRef)
}

/// 模型设置的全部内容,整份存 UserDefaults(ADR-0041)
struct ModelConfig: Codable, Equatable, Sendable {
    var providers: [ModelProvider] = []
    var decision: ModelRef?
    var vision: VisionChoice = .same

    var keyAccounts: Set<String> { Set(providers.compactMap(\.keyAccount)) }

    func entry(_ ref: ModelRef) -> (provider: ModelProvider, model: ModelEntry)? {
        guard let provider = providers.first(where: { $0.id == ref.provider }),
              let model = provider.models.first(where: { $0.id == ref.model }) else { return nil }
        return (provider, model)
    }

    /// 决策模型是智谱的:思考强度只有它认(设置页出不出那一项、输入卡片底排写不写强度)
    var decisionUsesZhipu: Bool { decision.flatMap(entry)?.provider.endpoint?.isGLM == true }

    /// 决策模型用的 Coding Plan 供应商;不是 Coding Plan 就是 nil
    var codingPlan: ModelProvider? { (decision.flatMap(entry)?.provider).flatMap { $0.endpoint?.isCodingPlan == true ? $0 : nil } }

    /// 加模型时型号表还不认得、按保底值存下的,认得以后换成表里的数。两个数都还是保底值才算:改过一项的是用户自己定的
    func refreshingFallbackLimits() -> ModelConfig {
        var refreshed = self
        refreshed.providers = providers.map { provider in
            guard let template = provider.endpoint.flatMap(ProviderTemplate.matching) else { return provider }
            var provider = provider
            provider.models = provider.models.map { model in
                guard model.contextWindow == ModelDefaults.contextWindow, model.maxOutputTokens == ModelDefaults.maxOutputTokens
                else { return model }
                var known = ModelDefaults.entry(for: model.id, template: template)
                known.seesImages = model.seesImages
                return known
            }
            return provider
        }
        return refreshed
    }

    /// 指向已经不在(或不再能看图)的模型的选择清掉
    func droppingDanglingReferences() -> ModelConfig {
        var cleaned = self
        if let decision, entry(decision) == nil { cleaned.decision = nil }
        if case .model(let ref) = vision, entry(ref)?.model.seesImages != true { cleaned.vision = .same }
        return cleaned
    }
}

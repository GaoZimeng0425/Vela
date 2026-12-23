import Foundation
import Provider

/// 从「一个决策模型 + 一个视觉模型」的旧设置搬成供应商清单。旧键只读、保留不删
enum ModelMigration {
    private static let legacyKeys = [
        ModelPreferences.endpointKey, ModelPreferences.brainKey, ModelPreferences.multimodalKey, ModelPreferences.visionKey,
        ModelPreferences.visionEndpointKey, ModelPreferences.brainSeesImagesKey, ModelPreferences.contextWindowKey,
        ModelPreferences.maxOutputTokensKey,
    ]

    /// nil = 没有可搬的(新用户)
    static func config(from defaults: UserDefaults, hasDefaultKey: Bool) -> ModelConfig? {
        guard hasDefaultKey || legacyKeys.contains(where: { defaults.object(forKey: $0) != nil }) else { return nil }
        let old = Legacy(defaults: defaults)
        var brain = old.entry(old.brain, seesImages: old.seesImages)
        var decisionProvider = provider(address: old.address)
        let decision = ModelRef(provider: decisionProvider.id, model: old.brain)
        var providers: [ModelProvider] = []
        var vision = VisionChoice.same
        if !old.seesImages {
            vision = .off
            if old.multimodal, let name = old.visionModel {
                let eyes = old.entry(name, seesImages: true)
                if old.visionIsElsewhere {
                    var other = provider(address: old.visionAddress)
                    other.models = [eyes]
                    providers = [other]
                    vision = .model(ModelRef(provider: other.id, model: name))
                } else if name == old.brain {
                    // 关了「能看图」但视觉模型名就是决策模型:图本来就发给它
                    brain.seesImages = true
                    vision = .same
                } else {
                    decisionProvider.models = [eyes]
                    vision = .model(ModelRef(provider: decisionProvider.id, model: name))
                }
            }
        }
        decisionProvider.models.insert(brain, at: 0)
        return ModelConfig(providers: [decisionProvider] + providers, decision: decision, vision: vision)
    }

    private static func provider(address: String) -> ModelProvider {
        let endpoint = try? ModelEndpoint.parse(address).get()
        let name = endpoint.map { ProviderTemplate.matching($0)?.name ?? URL(string: $0.origin)?.host() ?? $0.origin }
        return ModelProvider(id: UUID().uuidString, name: name ?? ProviderTemplate.custom.name, address: address, models: [], usesOriginKey: true)
    }

    /// 旧设置按旧代码的口径读出来的样子
    private struct Legacy {
        let address: String
        let visionAddress: String
        let visionIsElsewhere: Bool
        let brain: String
        /// nil = 没有视觉模型
        let visionModel: String?
        let multimodal: Bool
        let seesImages: Bool
        let contextWindow: Int
        let maxOutputTokens: Int

        init(defaults: UserDefaults) {
            func text(_ key: String) -> String {
                (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            func positive(_ key: String, _ fallback: Int) -> Int {
                defaults.integer(forKey: key) > 0 ? defaults.integer(forKey: key) : fallback
            }
            let stored = text(ModelPreferences.endpointKey)
            address = stored.isEmpty ? ModelEndpoint.defaultText : stored
            let eyesAt = text(ModelPreferences.visionEndpointKey)
            visionAddress = eyesAt.isEmpty ? address : eyesAt
            visionIsElsewhere = !eyesAt.isEmpty
                && (try? ModelEndpoint.parse(eyesAt).get())?.requestURL != (try? ModelEndpoint.parse(address).get())?.requestURL
            let name = text(ModelPreferences.brainKey)
            brain = name.isEmpty ? ModelPreferences.defaultBrain : name
            multimodal = defaults.object(forKey: ModelPreferences.multimodalKey) == nil
                || defaults.bool(forKey: ModelPreferences.multimodalKey)
            visionModel = ModelPreferences.effectiveVisionModel(
                stored: text(ModelPreferences.visionKey), visionEndpointText: eyesAt,
                brainEndpoint: try? ModelEndpoint.parse(address).get())
            seesImages = (defaults.object(forKey: ModelPreferences.brainSeesImagesKey) as? Bool)
                ?? ModelPreferences.defaultBrainSeesImages(multimodal: multimodal, brain: brain, vision: visionModel)
            contextWindow = positive(ModelPreferences.contextWindowKey, ModelPreferences.defaultContextWindow)
            maxOutputTokens = positive(ModelPreferences.maxOutputTokensKey, ModelPreferences.defaultMaxOutputTokens)
        }

        /// 旧设置的窗口与输出上限是全局的,搬到每个模型上
        func entry(_ id: String, seesImages: Bool) -> ModelEntry {
            ModelEntry(id: id, seesImages: seesImages, contextWindow: contextWindow, maxOutputTokens: maxOutputTokens)
        }
    }
}

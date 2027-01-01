import Foundation

enum ModelConfigError: LocalizedError, Equatable {
    case broken

    var errorDescription: String? {
        "存着的模型设置读不出来,没有覆盖它;到设置的「模型」页点「另存旧内容,重新配置」"
    }
}

/// 模型设置的存取:整份一个 JSON,读坏了不覆盖原文
struct ModelConfigStore: @unchecked Sendable {
    static let key = "vela.model.config"
    /// 读坏的原文另存到这里
    static let brokenKey = "vela.model.config.broken"

    enum Load: Equatable {
        case absent
        case loaded(ModelConfig)
        case broken
    }

    /// UserDefaults 本身线程安全
    let defaults: UserDefaults

    func load() -> Load {
        guard let stored = defaults.object(forKey: Self.key) else { return .absent }
        guard let text = stored as? String,
              let config = try? JSONDecoder().decode(ModelConfig.self, from: Data(text.utf8)) else { return .broken }
        return .loaded(config)
    }

    func save(_ config: ModelConfig) throws {
        guard load() != .broken else { throw ModelConfigError.broken }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        defaults.set(String(decoding: try encoder.encode(config), as: UTF8.self), forKey: Self.key)
    }

    /// 用户点了「另存旧内容」:原文挪到 `brokenKey`,换上一份空配置(不留空缺,免得下次启动又从旧键搬)
    func discardBroken() {
        guard load() == .broken else { return }
        defaults.set(defaults.object(forKey: Self.key), forKey: Self.brokenKey)
        defaults.removeObject(forKey: Self.key)
        try? save(ModelConfig())
    }

    /// 启动时读一次:没有新键就从旧键搬一次并存下。`hasDefaultKey`:默认智谱来源有没有 key(老用户可能一项设置都没改过)
    func loadAtLaunch(hasDefaultKey: Bool) -> (config: ModelConfig, problem: String?) {
        switch load() {
        case .loaded(let config):
            let refreshed = config.refreshingFallbackLimits()
            // 没存下也照用新的,下次启动再存
            if refreshed != config { try? save(refreshed) }
            return (refreshed, nil)
        case .broken: return (ModelConfig(), ModelConfigError.broken.errorDescription)
        case .absent:
            guard let migrated = ModelMigration.config(from: defaults, hasDefaultKey: hasDefaultKey) else {
                return (ModelConfig(), nil)
            }
            do {
                try save(migrated)
                return (migrated, nil)
            } catch {
                return (migrated, "模型设置没能存下:\(error.localizedDescription)")
            }
        }
    }
}

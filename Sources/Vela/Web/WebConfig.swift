import Foundation

/// 联网的设置(ADR-0048 第 3、6 条):两项各选一家,外加要自己填地址的服务的地址。key 不在这里
struct WebConfig: Codable, Equatable, Sendable {
    /// 选了「不用」
    static let off = ""
    static let standard = WebConfig(search: "parallel", fetch: "parallel")
    static let disabled = WebConfig(search: off, fetch: off)

    var search: String
    var fetch: String
    var addresses: [String: String] = [:]
}

enum WebConfigError: LocalizedError, Equatable {
    case broken
    case badAddress

    var errorDescription: String? {
        switch self {
        case .broken: "存着的联网设置读不出来,没有覆盖它;到设置的「联网」页点「另存旧内容,重新配置」"
        case .badAddress: "这个地址用不了,没有保存:要 https,或本机的 http,不能带用户名密码与参数"
        }
    }
}

/// 整份一个 JSON,读坏了不覆盖原文(同 ModelConfigStore)
struct WebConfigStore: @unchecked Sendable {
    static let key = "vela.web.config"
    static let brokenKey = "vela.web.config.broken"

    enum Load: Equatable {
        case absent
        case loaded(WebConfig)
        case broken
    }

    /// UserDefaults 本身线程安全
    let defaults: UserDefaults

    func load() -> Load {
        guard let stored = defaults.object(forKey: Self.key) else { return .absent }
        guard let text = stored as? String,
              let config = try? JSONDecoder().decode(WebConfig.self, from: Data(text.utf8)) else { return .broken }
        return .loaded(config)
    }

    /// 启动时用哪份:没存过用默认;读坏了两项都关掉——不能替用户把搜索词发给他没选的服务
    var effective: WebConfig {
        switch load() {
        case .absent: .standard
        case .loaded(let config): config
        case .broken: .disabled
        }
    }

    func save(_ config: WebConfig) throws {
        guard load() != .broken else { throw WebConfigError.broken }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        defaults.set(String(decoding: try encoder.encode(config), as: UTF8.self), forKey: Self.key)
    }

    func discardBroken() {
        guard load() == .broken else { return }
        defaults.set(defaults.object(forKey: Self.key), forKey: Self.brokenKey)
        defaults.removeObject(forKey: Self.key)
    }
}

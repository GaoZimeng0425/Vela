import Foundation
import Observation
import Provider

/// 设置「模型」页的数据与操作:每一步存下就生效(ADR-0041)
@MainActor
@Observable
final class ModelSettingsModel {
    private(set) var config: ModelConfig
    /// 读坏了、存不进去、钥匙串出错
    private(set) var problem: String?
    /// 删掉了正在用的模型之类要说一声的事
    private(set) var notice: String?
    /// 缺 key 的供应商;视图只读这份,不在画的时候读钥匙串
    private var missingKeys: Set<String> = []
    let keys: ModelKeyResolver
    private let store: ModelConfigStore
    private let onApply: (ModelConfig) -> Void

    init(store: ModelConfigStore, keys: ModelKeyResolver, problem: String? = nil,
         onApply: @escaping (ModelConfig) -> Void) {
        self.store = store
        self.keys = keys
        self.problem = problem
        self.onApply = onApply
        if case .loaded(let config) = store.load() { self.config = config } else { config = ModelConfig() }
        refreshKeys()
    }

    /// 决策模型看不了图时不列「和决策模型一样」
    var offersSameVision: Bool { config.decision.flatMap(config.entry)?.model.seesImages != false }
    /// 看图菜单里选中的那一项(总有对应的菜单项)
    var visionSelection: VisionChoice { config.vision == .same && !offersSameVision ? .off : config.vision }

    var isBroken: Bool { store.load() == .broken }

    /// 另存读坏的原文,重新开始配置
    func discardBroken() {
        store.discardBroken()
        adopt(ModelConfig(), notice: nil)
    }

    /// 返回存没存下;没存下的原因在 `problem`
    @discardableResult
    func setDecision(_ ref: ModelRef) -> Bool {
        var next = config
        next.decision = ref
        return commit(next)
    }

    func setVision(_ choice: VisionChoice) {
        var next = config
        next.vision = choice
        if commit(next) { notice = nil }
    }

    /// 弹窗的「保存」:key 与配置一起存。`key` 为空 = 不改存着的
    func save(_ provider: ModelProvider, key: String) throws {
        guard !isBroken else { throw ModelConfigError.broken }
        let old = config.providers.first { $0.id == provider.id }
        var provider = provider
        // 换了来源就不再沿用旧条目
        if let old, old.endpoint?.origin != provider.endpoint?.origin { provider.usesOriginKey = nil }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // 旧条目还有别的供应商在用:新 key 存成自己的一条,不连带换掉别人的
        if !key.isEmpty, provider.usesOriginKey == true,
           config.providers.contains(where: { $0.id != provider.id && $0.keyAccount == provider.keyAccount }) {
            provider.usesOriginKey = nil
        }
        if !key.isEmpty, let endpoint = provider.endpoint {
            try keys.keys.save(key, for: endpoint, provider: provider.keyID)
        }
        var next = config
        if let index = next.providers.firstIndex(where: { $0.id == provider.id }) {
            next.providers[index] = provider
        } else {
            next.providers.append(provider)
        }
        var result = next.droppingDanglingReferences()
        if result.decision == nil, config.decision == nil, let first = provider.models.first {
            result.decision = ModelRef(provider: provider.id, model: first.id)
        }
        let dropped = losses(from: config, to: result)
        try store.save(result)
        adopt(result, notice: dropped)
        old.map(deleteUnusedKey)
    }

    /// 删掉供应商;它的 key 条目没有别的供应商在用时一起删
    func delete(_ providerID: String) {
        guard let removed = config.providers.first(where: { $0.id == providerID }) else { return }
        var next = config
        next.providers.removeAll { $0.id == providerID }
        guard commit(next.droppingDanglingReferences()) else { return }
        deleteUnusedKey(of: removed)
    }

    /// 这个供应商发请求时有没有 key 可用(本机服务不需要)
    func hasKey(for provider: ModelProvider) -> Bool { !missingKeys.contains(provider.id) }

    func refreshKeys() {
        missingKeys = Set(config.providers.filter { provider in
            guard let endpoint = provider.endpoint else { return true }
            return !endpoint.isLoopback && keys.resolve(endpoint, provider: provider.keyID).key == nil
        }.map(\.id))
    }

    /// 只在配置已经存下之后调用
    private func deleteUnusedKey(of provider: ModelProvider) {
        guard let account = provider.keyAccount, !config.keyAccounts.contains(account) else { return }
        do { try keys.keys.delete(account: account) } catch {
            problem = "\(provider.name) 的旧 key 没删掉:\(ModelKeyError.describe(error))"
        }
    }

    /// 正在用的模型没了要说一声
    private func losses(from old: ModelConfig, to new: ModelConfig) -> String? {
        var lines: [String] = []
        if new.decision == nil, !new.providers.isEmpty { lines.append("原来在用的决策模型没有了,重新选一个。") }
        if case .model = old.vision, new.vision == .same {
            let sees = new.decision.flatMap(new.entry)?.model.seesImages == true
            lines.append("原来看图用的模型没有了," + (sees ? "现在和决策模型一样。" : "现在不看图。"))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "")
    }

    private func adopt(_ next: ModelConfig, notice: String?) {
        config = next
        problem = nil
        self.notice = notice
        refreshKeys()
        onApply(next)
    }

    @discardableResult
    private func commit(_ next: ModelConfig) -> Bool {
        let dropped = losses(from: config, to: next)
        do {
            try store.save(next)
        } catch {
            problem = error.localizedDescription
            return false
        }
        adopt(next, notice: dropped)
        return true
    }
}

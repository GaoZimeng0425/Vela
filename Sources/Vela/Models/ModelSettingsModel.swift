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
    }

    var isBroken: Bool { store.load() == .broken }

    /// 另存读坏的原文,重新开始配置
    func discardBroken() {
        store.discardBroken()
        problem = nil
    }

    func setDecision(_ ref: ModelRef) {
        var next = config
        next.decision = ref
        commit(next)
    }

    func setVision(_ choice: VisionChoice) {
        var next = config
        next.vision = choice
        commit(next)
    }

    /// 弹窗的「保存」:key 与配置一起存。`key` 为空 = 不改存着的
    func save(_ provider: ModelProvider, key: String) throws {
        guard !isBroken else { throw ModelConfigError.broken }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, let endpoint = provider.endpoint { try keys.keys.save(key, for: endpoint) }
        var next = config
        if let index = next.providers.firstIndex(where: { $0.id == provider.id }) {
            next.providers[index] = provider
        } else {
            next.providers.append(provider)
        }
        let cleaned = next.droppingDanglingReferences()
        var result = cleaned
        if result.decision == nil, config.decision == nil, let first = provider.models.first {
            result.decision = ModelRef(provider: provider.id, model: first.id)
        }
        try store.save(result)
        config = result
        problem = nil
        notice = config.decision == nil ? "原来在用的决策模型没有了,重新选一个。" : nil
        onApply(result)
    }

    /// 删掉供应商;同来源没有别的供应商在用时 key 一起删
    func delete(_ providerID: String) {
        guard let removed = config.providers.first(where: { $0.id == providerID }) else { return }
        var next = config
        next.providers.removeAll { $0.id == providerID }
        let cleaned = next.droppingDanglingReferences()
        guard commit(cleaned) else { return }
        notice = cleaned.decision == nil && !cleaned.providers.isEmpty ? "正在用的决策模型删掉了,重新选一个。" : nil
        guard let endpoint = removed.endpoint,
              !cleaned.providers.contains(where: { $0.endpoint?.origin == endpoint.origin }) else { return }
        do { try keys.keys.delete(for: endpoint) } catch {
            problem = "\(removed.name) 的 key 没删掉:\(ModelKeyError.describe(error))"
        }
    }

    /// 这个供应商发请求时有没有 key 可用(本机服务不需要)
    func hasKey(for provider: ModelProvider) -> Bool {
        guard let endpoint = provider.endpoint else { return false }
        return endpoint.isLoopback || keys.resolve(endpoint).key != nil
    }

    @discardableResult
    private func commit(_ next: ModelConfig) -> Bool {
        do {
            try store.save(next)
        } catch {
            problem = error.localizedDescription
            return false
        }
        config = next
        problem = nil
        notice = nil
        onApply(next)
        return true
    }
}

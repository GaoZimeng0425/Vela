import Foundation
import Observation
import Provider

/// 一个接口地址输入框:失焦、回车、页面消失时才提交;合法或留空才落盘,非法的不落盘并写明仍在用哪个
@MainActor
@Observable
final class ModelAddressFieldModel {
    /// 框里正在打的字
    var text: String
    /// 存着的那一份;key 行只跟着它走
    private(set) var stored: String
    private(set) var problem: String?
    private let emptyMeaning: String
    private let persist: (String) -> Void

    /// `emptyMeaning`:留空指什么(出错提示里用)
    init(stored: String, emptyMeaning: String, persist: @escaping (String) -> Void) {
        self.text = stored
        self.stored = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        self.emptyMeaning = emptyMeaning
        self.persist = persist
        if let failure = Self.failure(of: self.stored) { problem = "存着的地址没法用:\(failure.description)" }
    }

    private static func failure(of address: String) -> ModelEndpointProblem? {
        guard !address.isEmpty, case .failure(let failure) = ModelEndpoint.parse(address) else { return nil }
        return failure
    }

    /// 存着的地址指向哪:留空给 `fallback`,非法给 nil
    func endpoint(whenEmpty fallback: ModelEndpoint?) -> ModelEndpoint? {
        stored.isEmpty ? fallback : try? ModelEndpoint.parse(stored).get()
    }

    /// 框里的字和存着的不一样:还没提交,或提交了但地址非法
    var isPending: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines) != stored }

    func commit() {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != stored else {
            if Self.failure(of: stored) == nil { problem = nil }
            return
        }
        if let failure = Self.failure(of: typed) {
            let current = stored.isEmpty ? emptyMeaning : stored
            problem = "没写进去:\(failure.description)。现在存着、仍在用的是 \(current)"
            return
        }
        problem = nil
        stored = typed
        persist(typed)
    }
}

/// 一个 key 输入框的状态:存给哪个来源、现在有没有、保存与删除。永远不回显存着的 key
@MainActor
@Observable
final class ModelKeyFieldModel {
    enum Status: Equatable {
        case keychain
        case environment
        case missing
        case unreadable
    }

    var draft = ""
    private(set) var endpoint: ModelEndpoint?
    private(set) var status: Status = .missing
    /// 钥匙串里已经有了,环境变量或 ~/.zshrc 里那一行还在
    private(set) var hasLeftoverEnvironmentKey = false
    private(set) var problem: String?
    private let resolver: ModelKeyResolver

    init(resolver: ModelKeyResolver) {
        self.resolver = resolver
    }

    /// 地址变了:来源不同就清掉没存的输入,免得存给别的主机
    func show(_ new: ModelEndpoint?) {
        if new?.origin != endpoint?.origin {
            draft = ""
            problem = nil
        }
        endpoint = new
        refresh()
    }

    func save() {
        guard let endpoint else {
            problem = "先把接口地址改对"
            return
        }
        perform {
            try resolver.keys.save(draft, for: endpoint)
            draft = ""
        }
    }

    func remove() {
        guard let endpoint else { return }
        perform { try resolver.keys.delete(for: endpoint) }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            problem = nil
            refresh()
        } catch {
            problem = ModelKeyError.describe(error)
        }
    }

    private func refresh() {
        hasLeftoverEnvironmentKey = false
        guard let endpoint else {
            status = .missing
            return
        }
        let resolved = resolver.resolve(endpoint)
        if let failure = resolved.problem {
            status = .unreadable
            problem = failure
            return
        }
        switch resolved.source {
        case .keychain:
            status = .keychain
            hasLeftoverEnvironmentKey = resolver.hasEnvironmentKey(for: endpoint)
        case .environment: status = .environment
        case nil: status = .missing
        }
    }
}

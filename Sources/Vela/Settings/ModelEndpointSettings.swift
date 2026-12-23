import Foundation
import Observation
import Provider

/// 一个接口地址输入框:合法或留空才落盘,非法的不落盘并给原因(同数字项的做法)
@MainActor
@Observable
final class ModelAddressFieldModel {
    var text: String {
        didSet { commit() }
    }
    private(set) var problem: String?
    private let persist: (String) -> Void

    init(stored: String, persist: @escaping (String) -> Void) {
        self.text = stored
        self.persist = persist
        if case .failure(let failure)? = parsed { problem = failure.description }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var parsed: Result<ModelEndpoint, ModelEndpointProblem>? {
        trimmed.isEmpty ? nil : ModelEndpoint.parse(trimmed)
    }

    /// 框里现在指向哪:留空给 `fallback`,非法给 nil
    func endpoint(whenEmpty fallback: ModelEndpoint?) -> ModelEndpoint? {
        guard let parsed else { return fallback }
        return try? parsed.get()
    }

    private func commit() {
        if case .failure(let failure)? = parsed {
            problem = "没写进去:\(failure.description)"
            return
        }
        problem = nil
        persist(trimmed)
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
        case .keychain: status = .keychain
        case .environment: status = .environment
        case nil: status = .missing
        }
    }
}

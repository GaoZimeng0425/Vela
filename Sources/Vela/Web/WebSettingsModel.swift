import Foundation
import Observation
import WebAccess

/// 设置「联网」页的数据与操作:每一步存下就生效;请求只在点「测试」时发
@MainActor
@Observable
final class WebSettingsModel {
    enum TestState: Equatable {
        case running
        case passed(seconds: Double)
        case failed(String)
    }

    private(set) var config: WebConfig
    private(set) var problem: String?
    private(set) var tests: [String: TestState] = [:]
    /// 视图只读这份,不在画的时候读钥匙串
    private(set) var storedKeys: [String: String]
    private let keys: WebKeyStore
    private let store: WebConfigStore
    private let transport: any WebTransport
    private let onApply: (WebConfig, [String: String]) -> Void

    init(store: WebConfigStore, keys: WebKeyStore, transport: any WebTransport, problem: String? = nil,
         onApply: @escaping (WebConfig, [String: String]) -> Void) {
        self.store = store
        self.keys = keys
        self.transport = transport
        self.problem = problem
        self.onApply = onApply
        config = store.effective
        storedKeys = WebAssembly.readKeys(keys).keys
    }

    var isBroken: Bool { store.load() == .broken }

    func discardBroken() {
        store.discardBroken()
        problem = nil
        adopt(.standard)
    }

    func setSearch(_ id: String) {
        var next = config
        next.search = id
        commit(next)
    }

    func setFetch(_ id: String) {
        var next = config
        next.fetch = id
        commit(next)
    }

    func hasKey(_ service: WebService) -> Bool { storedKeys[service.id] != nil }

    func address(_ service: WebService) -> String {
        if case .address(let standard) = service.requirement { return config.addresses[service.id] ?? standard }
        return service.host
    }

    /// 这一行右边说明填了什么
    func state(_ service: WebService) -> String {
        switch service.requirement {
        case .optionalKey: hasKey(service) ? "已填 key" : "没填 key,也能用"
        case .requiredKey: hasKey(service) ? "已填 key" : "缺 key"
        case .address: "不用 key"
        }
    }

    /// 选中的那家缺什么;不缺(或选了「不用」)是 nil
    func missing(_ id: String) -> String? {
        guard id != WebConfig.off else { return nil }
        guard let service = WebService.named(id) else { return "不认识的服务「\(id)」,重新选一家" }
        guard service.provider(key: storedKeys[id], address: config.addresses[id], transport: transport) == nil else {
            return nil
        }
        if case .address = service.requirement { return "\(service.name) 的地址用不了:要 https,或本机的 http" }
        return "\(service.name) 缺 key,填上才能用"
    }

    /// 弹窗的「保存」。`key` 为空 = 不改存着的;`address` 只给要填地址的那家
    func save(_ service: WebService, key: String, address: String) throws {
        guard !isBroken else { throw WebConfigError.broken }
        var next = config
        if case .address(let standard) = service.requirement {
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            next.addresses[service.id] = trimmed.isEmpty || trimmed == standard ? nil : trimmed
        }
        if !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try keys.save(key, for: service.id)
        }
        try store.save(next)
        tests[service.id] = nil
        storedKeys = WebAssembly.readKeys(keys).keys
        adopt(next)
    }

    /// 删掉存着的 key 或地址
    func remove(_ service: WebService) {
        do {
            try keys.delete(for: service.id)
        } catch {
            problem = "\(service.name) 的 key 没删掉:\(ModelKeyError.describe(error))"
        }
        storedKeys = WebAssembly.readKeys(keys).keys
        tests[service.id] = nil
        var next = config
        next.addresses[service.id] = nil
        commit(next)
    }

    func canRemove(_ service: WebService) -> Bool { hasKey(service) || config.addresses[service.id] != nil }

    /// 用弹窗里正填着的(空的用存着的)搜一次
    func test(_ service: WebService, key: String = "", address: String? = nil) async {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let provider = service.provider(key: typed.isEmpty ? storedKeys[service.id] : typed,
                                              address: address ?? config.addresses[service.id], transport: transport) else {
            tests[service.id] = .failed(service.requirement == .requiredKey ? "还没填 key" : "地址用不了")
            return
        }
        tests[service.id] = .running
        let started = ContinuousClock.now
        do {
            _ = try await provider.search("Swift")
            let spent = started.duration(to: .now).components
            tests[service.id] = .passed(seconds: Double(spent.seconds) + Double(spent.attoseconds) / 1e18)
        } catch {
            tests[service.id] = .failed(error.localizedDescription)
        }
    }

    private func commit(_ next: WebConfig) {
        do {
            try store.save(next)
        } catch {
            problem = error.localizedDescription
            return
        }
        problem = nil
        adopt(next)
    }

    private func adopt(_ next: WebConfig) {
        config = next
        onApply(next, storedKeys)
    }
}

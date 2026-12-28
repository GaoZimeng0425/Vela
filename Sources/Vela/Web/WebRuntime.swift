import AgentCore
import Foundation
import WebAccess

/// 现在选中的联网服务:设置改了换掉里面这份,下一次调用就用新的
final class WebRuntime: WebAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var config: WebConfig
    private var keys: [String: String]
    private let transport: any WebTransport
    private var changes = 0

    var revision: Int { lock.withLock { changes } }

    init(config: WebConfig, keys: [String: String], transport: any WebTransport) {
        self.config = config
        self.keys = keys
        self.transport = transport
    }

    func apply(_ config: WebConfig, keys: [String: String]) {
        lock.withLock {
            self.config = config
            self.keys = keys
            changes += 1
        }
    }

    func searchProvider() -> (any WebSearchProvider)? { provider(\.search) }
    func fetchProvider() -> (any WebFetchProvider)? { provider(\.fetch) }

    private func provider(_ choice: KeyPath<WebConfig, String>) -> WebService.Provider? {
        let (id, key, address) = lock.withLock {
            let id = config[keyPath: choice]
            return (id, keys[id], config.addresses[id])
        }
        return WebService.named(id)?.provider(key: key, address: address, transport: transport)
    }
}

/// 没配好的那个工具不进目录,调了也拒(ADR-0048 第 5 条;同 VisionGatedTools)。只看填没填,不发请求去试
struct WebGatedTools: ToolExecuting {
    let inner: any ToolExecuting
    let access: any WebAccessing

    private var hidden: Set<String> {
        var names: Set<String> = []
        if access.searchProvider() == nil { names.insert("web_search") }
        if access.fetchProvider() == nil { names.insert("web_fetch") }
        return names
    }

    var specs: [ToolSpec] {
        let hidden = hidden
        return inner.specs.filter { !hidden.contains($0.name) }
    }

    func prepare() async { await inner.prepare() }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard !hidden.contains(call.name) else {
            return .failure("现在没有可用的联网服务,\(call.name) 用不了;请用户到设置「联网」页看看缺什么")
        }
        return try await inner.execute(call)
    }
}

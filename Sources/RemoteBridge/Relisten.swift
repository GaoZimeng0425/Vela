import Foundation

/// 在监听方案的一个地址上听着的服务端(herdr 叫 Listener,与接缝里的 `RemoteListener` 撞义,改名)。
/// `stop` 只生效一次:重听与停机可能都要停同一个。
public final class RemoteEndpoint: @unchecked Sendable {
    /// 监听方案里的那个地址(配对码、状态用它)
    public let host: String
    public let server: RemoteServer

    private let lock = NSLock()
    private var stopped = false

    public init(host: String, server: RemoteServer) {
        self.host = host
        self.server = server
    }

    public func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        if first { server.stop() }
    }
}

/// 让监听的地址跟上 `hosts`(ADR-0036 第 3.6 节):先起缺的,再停多的——两个地址都活着的那一小段里
/// 新旧都能连。缺的有一个起不来:这一轮新起的都停掉、原来的不动,错原样抛出去。
public func relisten(
    from old: [RemoteEndpoint],
    on hosts: [String],
    serve: @Sendable (_ host: String) async throws -> RemoteServer
) async throws -> [RemoteEndpoint] {
    func binds(_ endpoint: RemoteEndpoint, to host: String) -> Bool { NetPolicy.sameAddress(endpoint.host, host) }
    let kept = old.filter { endpoint in hosts.contains { binds(endpoint, to: $0) } }
    var started: [RemoteEndpoint] = []
    for host in hosts
        where !kept.contains { binds($0, to: host) } && !started.contains { binds($0, to: host) } {
        do {
            started.append(RemoteEndpoint(host: host, server: try await serve(host)))
        } catch {
            started.forEach { $0.stop() }
            throw error
        }
    }
    old.filter { endpoint in !hosts.contains { binds(endpoint, to: $0) } }.forEach { $0.stop() }
    return kept + started
}

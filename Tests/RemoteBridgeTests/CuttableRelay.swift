import Foundation
import Network

/// 夹在客户端与服务端中间的一根线:原样转发,`cut()` 时两头直接断(网没了、手机没电),不走任何正常的收尾
final class CuttableRelay: @unchecked Sendable {
    private let listener: NWListener
    private let target: NWEndpoint.Port
    private let queue = DispatchQueue(label: "CuttableRelay")
    private var ends: [NWConnection] = []

    /// 只绑回环,端口由系统分配(开好之前是 nil)
    init(to port: Int) throws {
        guard let target = NWEndpoint.Port(rawValue: UInt16(port)) else { throw CocoaError(.coderInvalidValue) }
        self.target = target
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.join($0) }
        listener.start(queue: queue)
    }

    var port: Int? {
        guard case .ready = listener.state, let port = listener.port, port != .any else { return nil }
        return Int(port.rawValue)
    }

    func cut() {
        queue.sync {
            listener.cancel()
            ends.forEach { $0.forceCancel() }
            ends = []
        }
    }

    private func join(_ client: NWConnection) {
        let server = NWConnection(host: "127.0.0.1", port: target, using: .tcp)
        ends += [client, server]
        for end in [client, server] { end.start(queue: queue) }
        pump(client, server)
        pump(server, client)
    }

    private func pump(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, ended, error in
            if let data, !data.isEmpty { to.send(content: data, completion: .idempotent) }
            if !ended, error == nil { self?.pump(from, to) }
        }
    }
}

import Foundation
import Network
import Synchronization

/// 等授权页跳回来:只在登录期间听 127.0.0.1 的一个临时端口,收到一次就关。
/// 对不对得上(state、授权码)不在这里判,地址原样交给 SDK
final class LoopbackCallback: Sendable {
    private static let path = "/callback"
    private static let headLimit = 16 * 1024

    private let listener: NWListener
    /// nil:没等到就关了
    private let arrival = OneShot<URL?>()
    /// 连上来、还没说完话的
    private let pending = Mutex<[ObjectIdentifier: NWConnection]>([:])

    private init(listener: NWListener) { self.listener = listener }

    static func listen() async throws -> LoopbackCallback {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let callback = LoopbackCallback(listener: try NWListener(using: parameters))
        let ready = OneShot<NWError?>()
        callback.listener.newConnectionHandler = { [weak callback] in callback?.accept($0) }
        callback.listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .cancelled: ready.resolve(nil)
            case .failed(let error), .waiting(let error): ready.resolve(error)
            default: break
            }
        }
        callback.listener.start(queue: .global(qos: .userInitiated))
        if let error = await ready.value() {
            callback.close()
            throw error
        }
        return callback
    }

    /// 写进授权请求的回调地址
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(Self.path)")! }

    /// 等它跳回来;先被关掉了就抛 CancellationError
    func wait() async throws -> URL {
        guard let url = await arrival.value() else { throw CancellationError() }
        return url
    }

    /// 关几次都行
    func close() {
        listener.cancel()
        arrival.resolve(nil)
        let left = pending.withLock { pending in
            defer { pending = [:] }
            return pending.values.map(\.self)
        }
        left.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        pending.withLock { $0[ObjectIdentifier(connection)] = connection }
        connection.start(queue: .global(qos: .userInitiated))
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                answer(connection, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if isComplete || error != nil || buffer.count > Self.headLimit {
                drop(connection)
            } else {
                receive(connection, buffer)
            }
        }
    }

    private func answer(_ connection: NWConnection, head: String) {
        let line = head.prefix { $0 != "\r\n" }.split(separator: " ")
        guard line.count == 3, line[0] == "GET", line[1].prefix(while: { $0 != "?" }) == Self.path,
              let arrived = URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(line[1])")
        else { return reply(connection, status: "404 Not Found", text: "这里只等授权页跳回来。") } // 浏览器顺手要图标之类:接着等
        listener.cancel()
        reply(connection, status: "200 OK", text: "Vela 收到了授权页的回话,回到 Vela 看结果。这一页可以关了。")
        arrival.resolve(arrived)
    }

    /// 页面里不抄请求带来的任何东西
    private func reply(_ connection: NWConnection, status: String, text: String) {
        let page = "<!doctype html><meta charset=\"utf-8\"><title>Vela</title><p>\(text)</p>"
        let head = ["HTTP/1.1 \(status)", "Content-Type: text/html; charset=utf-8", "Content-Length: \(page.utf8.count)",
                    "Cache-Control: no-store", "Referrer-Policy: no-referrer", "Content-Security-Policy: default-src 'none'", "Connection: close"]
        pending.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.send(content: Data((head.joined(separator: "\r\n") + "\r\n\r\n" + page).utf8),
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private func drop(_ connection: NWConnection) {
        pending.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.cancel()
    }
}

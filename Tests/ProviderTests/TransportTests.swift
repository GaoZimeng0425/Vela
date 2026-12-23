import Foundation
import Network
import Testing
import AgentCore
@testable import Provider

/// 本机回环上的一次性 HTTP 服务:收到请求就记一笔、回固定的响应。测试结束即停
private final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var received = 0
    var requestCount: Int { lock.withLock { received } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    private init(listener: NWListener) { self.listener = listener }

    static func start(response: @escaping @Sendable () -> String) async throws -> LoopbackServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let server = LoopbackServer(listener: try NWListener(using: parameters, on: .any))
        server.listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                guard data != nil else { return }
                server.lock.withLock { server.received += 1 }
                connection.send(content: Data(response().utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let states = AsyncStream<Bool> { continuation in
            server.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(true); continuation.finish()
                case .failed, .cancelled: continuation.yield(false); continuation.finish()
                default: break
                }
            }
        }
        server.listener.start(queue: .global())
        for await ready in states {
            guard ready else { break }
            return server
        }
        throw ModelError.transportFailed("测试服务起不来")
    }

    func stop() { listener.cancel() }
}

@Suite("模型请求的传输", .timeLimit(.minutes(1)))
struct TransportTests {
    @Test("重定向一律不跟:目标收不到请求,按 HTTP 错误报", arguments: [301, 302, 303, 307, 308])
    func redirectRefused(status: Int) async throws {
        let target = try await LoopbackServer.start { "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        defer { target.stop() }
        let location = "http://127.0.0.1:\(target.port)/elsewhere"
        let origin = try await LoopbackServer.start {
            "HTTP/1.1 \(status) Moved\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { origin.stop() }
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(origin.port)/v1/chat/completions")))
        request.httpMethod = "POST"
        request.httpBody = Data("conversation".utf8)
        request.timeoutInterval = 10

        let (_, response) = try await OpenAICompatibleClient.urlSessionTransport(request)

        #expect(response.statusCode == status)
        #expect(origin.requestCount == 1)
        #expect(target.requestCount == 0)
    }

    @Test("回环主机走不经系统代理的会话,别的主机走共享会话", arguments: [
        ("http://localhost:11434/v1", true), ("http://127.0.0.1/v1", true), ("http://[::1]:8080/v1", true),
        ("https://api.example.com/v1", false), ("https://localhost.example.com/v1", false),
    ])
    func loopbackSkipsProxy(address: String, loopback: Bool) throws {
        let url = try ModelEndpoint.parse(address).get().requestURL
        let session = OpenAICompatibleClient.session(for: url)
        #expect((session === URLSession.shared) == !loopback)
        if loopback { #expect(session.configuration.connectionProxyDictionary?.isEmpty == true) }
    }
}

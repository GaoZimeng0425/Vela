import Foundation
import Network
import Testing
@testable import EventCore
@testable import Vela

/// Webhook 入口接上真监听(回环随机端口)与真 EventHub:验签不过不产生事件(第 6 节第 8 步验收第一条)
@Suite("WebhookSource", .timeLimit(.minutes(1)))
struct WebhookSourceTests {
    private let secret = WebhookRequestTests.secret

    private func post(_ port: UInt16, name: String = "github", body: Data, delivery: String = UUID().uuidString,
                      signature: String? = nil) async throws -> (Int, String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/webhook/\(name)")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(delivery, forHTTPHeaderField: "X-Vela-Delivery")
        request.setValue(signature ?? WebhookSignature.header(body: body, secret: secret), forHTTPHeaderField: "X-Vela-Signature")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    private func makeSource(_ hub: EventHub) -> WebhookSource {
        let source = WebhookSource { event in await hub.submit(event, from: TriggerConfig.webhookEntry) }
        source.update([WebhookRequestTests.github])
        return source
    }

    @Test("签对了 202、事件进日志库(来源 webhook);同一投递号再来 200、只有一条;签错 401、不写库;没配的名字 404")
    func endToEnd() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let source = makeSource(hub)
        defer { source.stop() }
        let port = try await source.start(port: 0)
        #expect(port != 0)
        let body = Data(#"{"ref": "main"}"#.utf8)
        #expect(try await post(port, body: body, delivery: "d-1").0 == 202)
        #expect(try await post(port, body: body, delivery: "d-1").0 == 200)
        let bad = try await post(port, body: body, delivery: "d-2", signature: WebhookSignature.header(body: body, secret: "wrong-secret-000000"))
        #expect(bad.0 == 401 && !bad.1.contains(secret))
        #expect(try await post(port, name: "gitlab", body: body).0 == 404)
        let events = try store.events(ofType: "webhook.*").events
        #expect(events.map(\.id) == ["d-1"])
        #expect(events.first?.source == "webhook" && events.first?.type == "webhook.github")
        #expect(BuiltinRoutes.table.targets(forType: "webhook.github", source: "webhook") == ["main"])
    }

    @Test("事件日志打不开:503,对方可重发")
    func unavailableHub() async throws {
        let source = makeSource(EventHub(unavailable: "坏了"))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        #expect(try await post(port, body: Data("{}".utf8)).0 == 503)
    }

    @Test("去掉配置里的 webhook 后再来:404")
    func removedWebhook() async throws {
        let store = EventStore.inMemory()
        let source = makeSource(EventHub(store: store, routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        source.update([])
        #expect(try await post(port, body: Data("{}".utf8)).0 == 404)
        #expect(try store.events(ofType: "webhook.*").events.isEmpty)
    }

    @Test("只绑回环:从本机的非回环地址连同一端口连不上")
    func loopbackOnly() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        guard let address = Self.nonLoopbackIPv4() else { return }  // 没有别的网卡地址:无从验证
        let connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let outcome = FirstState()
        let reached = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                outcome.set(done)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: outcome.finish(true)
                    case .waiting, .failed: outcome.finish(false)
                    default: break
                    }
                }
                connection.start(queue: .global())
            }
        } onCancel: {
            outcome.finish(true)
        }
        connection.cancel()
        #expect(!reached, "从 \(address) 连上了")
    }

    private static func nonLoopbackIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0, entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            return String(cString: host)
        }
        return nil
    }
}

/// 连接的第一个结论(连上 / 连不上 / 被取消),只恢复一次
private final class FirstState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func set(_ continuation: CheckedContinuation<Bool, Never>) {
        let early = lock.withLock { () -> Bool? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(returning: early) }
    }

    func finish(_ value: Bool) {
        let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

import Foundation
import Network
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

/// Webhook 入口接上真监听(回环随机端口)与真 EventHub:验签不过不产生事件(第 6 节第 8 步验收第一条)。
/// 等的都是确定信号(回包、连接结束);Suite 一分钟时限兜底,被取消的等待立即恢复并记失败
@Suite("WebhookSource", .timeLimit(.minutes(5)))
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
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    /// 时限默认放到 600 秒:机器慢时,占着名额的连接不能先被读头时限断掉
    private func makeSource(_ hub: EventHub, readTimeout: TimeInterval = 600,
                            onBadSignature: @escaping @Sendable (String) -> Void = { _ in }) -> WebhookSource {
        let source = WebhookSource(readTimeout: readTimeout, handOverTimeout: 600, onBadSignature: onBadSignature) { event in
            await hub.submit(event, from: TriggerConfig.webhookEntry)
        }
        source.update([WebhookRequestTests.github, WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: secret)], hosts: [])
        return source
    }

    /// 签好名的原始请求头(正文另发)
    private func rawHead(_ body: Data, length: Int? = nil, host: String = "127.0.0.1", extra: [String] = []) -> Data {
        let lines = ["POST /webhook/github HTTP/1.1", "Host: \(host)", "Content-Length: \(length ?? body.count)",
                     "X-Vela-Delivery: \(UUID().uuidString)",
                     "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: secret))"] + extra
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    @Test("签对了 202、事件进日志库(来源 webhook);同一投递号再来 200;签错 401、不写库、报名字;没配的名字 404")
    func endToEnd() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let rejected = NameLog()
        let source = makeSource(hub, onBadSignature: rejected.append)
        defer { source.stop() }
        let port = try await source.start(port: 0)
        #expect(port != 0)
        let body = Data(#"{"ref": "main"}"#.utf8)
        #expect(try await post(port, body: body, delivery: "d-1").0 == 202)
        #expect(try await post(port, body: body, delivery: "d-1").0 == 200)
        #expect(try await post(port, name: "ci", body: body, delivery: "d-1").0 == 202) // 别的名字同一投递号
        let bad = try await post(port, body: body, delivery: "d-2", signature: WebhookSignature.header(body: body, secret: "wrong-secret-000000"))
        #expect(bad.0 == 401 && !bad.1.contains(secret))
        #expect(try await post(port, name: "ci", body: body, signature: "sha256=00").0 == 401) // 写法不对,不读正文
        #expect(try await post(port, name: "gitlab", body: body).0 == 404)
        #expect(rejected.names == ["github", "ci"])
        let events = try store.events(ofType: "webhook.*").events
        #expect(events.map(\.id) == ["github/d-1", "ci/d-1"])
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
        source.update([], hosts: [])
        #expect(try await post(port, body: Data("{}".utf8)).0 == 404)
        #expect(try store.events(ofType: "webhook.*").events.isEmpty)
    }

    @Test("时限内没读完:408,不交 hub")
    func readTimeout() async throws {
        let store = EventStore.inMemory()
        let source = makeSource(EventHub(store: store, routes: BuiltinRoutes.table), readTimeout: 0.3)
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let body = Data("{}".utf8)
        let client = try await RawClient.connect(port)
        await client.send(rawHead(body)) // 正文一直不发
        #expect(await client.readAll().hasPrefix("HTTP/1.1 408 "))
        #expect(try store.events(ofType: "webhook.*").events.isEmpty)
    }

    @Test("配置 hosts 里的隧道域名 202;没配的 421;热重载换 hosts 后生效")
    func tunnelHosts() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let body = Data("{}".utf8)
        func send(_ host: String) async throws -> String {
            let client = try await RawClient.connect(port)
            await client.send(rawHead(body, host: host) + body)
            return await client.readAll()
        }
        #expect(try await send("abc.ngrok.app").hasPrefix("HTTP/1.1 421 "))
        source.update([WebhookRequestTests.github], hosts: ["abc.ngrok.app"])
        #expect(try await send("abc.ngrok.app").hasPrefix("HTTP/1.1 202 "))
        let refused = try await send("other.ngrok.app")
        #expect(refused.hasPrefix("HTTP/1.1 421 ") && !refused.contains("other.ngrok.app"))
    }

    @Test("交给 hub 后迟迟没结果:到时限回 503;stop 断开已交 hub 的连接")
    func handOverTimeoutAndStop() async throws {
        let gate = HubGate()
        let source = WebhookSource(readTimeout: 600, handOverTimeout: 0.3) { _ in await gate.wait() }
        source.update([WebhookRequestTests.github], hosts: [])
        defer {
            source.stop()
            gate.open()
        }
        let port = try await source.start(port: 0)
        let body = Data("{}".utf8)
        let slow = try await RawClient.connect(port)
        await slow.send(rawHead(body) + body)
        #expect(await slow.readAll().hasPrefix("HTTP/1.1 503 "))

        let stopped = WebhookSource(readTimeout: 600, handOverTimeout: 600) { _ in await gate.wait() }
        stopped.update([WebhookRequestTests.github], hosts: [])
        let stoppedPort = try await stopped.start(port: 0)
        let client = try await RawClient.connect(stoppedPort)
        await client.send(rawHead(body) + body)
        await gate.untilWaiting(2) // 第二个请求已交到 hub
        stopped.stop()
        #expect(await client.readAll().isEmpty) // 断开,不回包
    }

    @Test("交出未回的请求攒到上限:新请求直接 503,不再交 hub")
    func pendingHandOverLimit() async throws {
        let gate = HubGate()
        let source = WebhookSource(readTimeout: 600, handOverTimeout: 0.05) { _ in await gate.wait() }
        source.update([WebhookRequestTests.github], hosts: [])
        defer {
            source.stop()
            gate.open()
        }
        let port = try await source.start(port: 0)
        let body = Data("{}".utf8)
        for _ in 0..<WebhookSource.maxPendingHandOvers {
            let client = try await RawClient.connect(port)
            await client.send(rawHead(body) + body)
            #expect(await client.readAll().hasPrefix("HTTP/1.1 503 ")) // 交付时限到,hub 还挂着
        }
        await gate.untilWaiting(WebhookSource.maxPendingHandOvers)
        let extra = try await RawClient.connect(port)
        await extra.send(rawHead(body) + body)
        let reply = await extra.readAll()
        #expect(reply.hasPrefix("HTTP/1.1 503 ") && reply.contains("积压"))
        #expect(gate.arrivedCount == WebhookSource.maxPendingHandOvers)
    }

    @Test("Expect: 100-continue:先回 100,收完正文再 202")
    func expectContinue() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let body = Data("{}".utf8)
        let client = try await RawClient.connect(port)
        await client.send(rawHead(body, extra: ["Expect: 100-continue"]))
        #expect(await client.read(until: "\r\n\r\n") == "HTTP/1.1 100 Continue\r\n\r\n")
        await client.send(body)
        #expect(await client.readAll().hasPrefix("HTTP/1.1 202 "))
    }

    @Test("正文比 Content-Length 短就断:400;请求头超过 16 KiB:431")
    func shortBodyAndLargeHead() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let short = try await RawClient.connect(port)
        await short.send(rawHead(Data("{}".utf8), length: 10) + Data("{}".utf8), finish: true)
        #expect(await short.readAll().hasPrefix("HTTP/1.1 400 "))
        let large = try await RawClient.connect(port)
        await large.send(Data(("POST /webhook/github HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 17 * 1024)).utf8))
        #expect(await large.readAll().hasPrefix("HTTP/1.1 431 "))
    }

    @Test("同时连接满 8 个:第 9 个回 503")
    func connectionLimit() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        var held: [RawClient] = []
        for _ in 0..<WebhookSource.maxConnections {
            let client = try await RawClient.connect(port)
            await client.send(rawHead(Data("{}".utf8), extra: ["Expect: 100-continue"]))
            // 收到 100 = 服务端已接下这个连接并读完了头
            #expect(await client.read(until: "\r\n\r\n").hasPrefix("HTTP/1.1 100 "))
            held.append(client)
        }
        let extra = try await RawClient.connect(port)
        #expect(await extra.readAll().hasPrefix("HTTP/1.1 503 "))
        for client in held { client.cancel() }
    }

    @Test("只绑回环:从本机的非回环地址连同一端口连不上")
    func loopbackOnly() async throws {
        let source = makeSource(EventHub(store: EventStore.inMemory(), routes: BuiltinRoutes.table))
        defer { source.stop() }
        let port = try await source.start(port: 0)
        guard let address = Self.nonLoopbackIPv4() else { return } // 没有别的网卡地址:无从验证
        let connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let outcome = Once<Reach>()
        let reached = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Reach, Never>) in
                outcome.set(done)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: outcome.finish(.reached)
                    case .waiting, .failed: outcome.finish(.refused)
                    default: break
                    }
                }
                connection.start(queue: .global())
            }
        } onCancel: {
            outcome.finish(.timedOut)
        }
        connection.cancel()
        #expect(reached == .refused, "从 \(address) 连接的结果:\(reached)")
    }

    private enum Reach: Sendable { case reached, refused, timedOut }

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

/// 假 hub:交进来的都挂住,open 后一起放;untilWaiting 等到挂住的个数(确定信号,不轮询)
private final class HubGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var arrived = 0
    private var watchers: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelled = false

    /// 假 hub 的挂点:交进来的请求停在这里,open 后一起放。故意的无限期等待,不包 `TestWaits.bounded`——
    /// 停在这里的是被测那一方的任务(交付超时会被它取消),包了的话取消会被当成一条失败记在测试头上;
    /// 测试这一侧等「挂住的个数」(`untilWaiting`)已带上限,不会挂住
    func wait() async -> IntakeOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (resumeNow, ready) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                arrived += 1
                let ready = watchers.filter { $0.0 <= arrived }.map(\.1)
                watchers.removeAll { $0.0 <= arrived }
                if opened { return (true, ready) }
                waiting.append(continuation)
                return (false, ready)
            }
            ready.forEach { $0.resume() }
            if resumeNow { continuation.resume() }
        }
        return .refused
    }

    var arrivedCount: Int { lock.withLock { arrived } }

    /// 等到挂住的个数;到上限(默认 5 秒)没到齐:记一条失败、不再等。被取消(超过套件时限)时同样立即返回
    func untilWaiting(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedUntilWaiting(count) }
    }

    private func unboundedUntilWaiting(_ count: Int) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if arrived >= count || cancelled { return true }
                    watchers.append((count, continuation))
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                cancelled = true
                defer { watchers = [] }
                return watchers.map(\.1)
            }
            pending.forEach { $0.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            defer { waiting = [] }
            return waiting
        }
        pending.forEach { $0.resume() }
    }
}

/// 收集验签失败报上来的名字
private final class NameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var names: [String] { lock.withLock { stored } }
    func append(_ name: String) { lock.withLock { stored.append(name) } }
}

/// 一次性结果:先到的那个恢复等待,只恢复一次(取消也走这里,不会挂住)
final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var result: Value?

    func set(_ continuation: CheckedContinuation<Value, Never>) {
        let early = lock.withLock { () -> Value? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(returning: early) }
    }

    func finish(_ value: Value) {
        let pending = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }

    /// 带取消:被取消时以 fallback 恢复
    static func wait(fallback: Value, _ start: @escaping (Once<Value>) -> Void) async -> Value {
        let once = Once<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { once.set($0); start(once) }
        } onCancel: {
            once.finish(fallback)
        }
    }
}

/// 原始 TCP 客户端:发字节、按块收,用来造 URLSession 造不出的请求
final class RawClient: @unchecked Sendable {
    private let connection: NWConnection
    private var received = Data()
    private var closed = false

    private init(_ connection: NWConnection) {
        self.connection = connection
    }

    static func connect(_ port: UInt16) async throws -> RawClient {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let ready = await Once<Bool>.wait(fallback: false) { once in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(true)
                case .failed, .waiting, .cancelled: once.finish(false)
                default: break
                }
            }
            connection.start(queue: .global())
        }
        guard ready else {
            connection.cancel()
            throw CancellationError()
        }
        return RawClient(connection)
    }

    /// 发出去;finish = 发完半关(对方读到结束)
    func send(_ data: Data, finish: Bool = false) async {
        _ = await Once<Bool>.wait(fallback: false) { once in
            self.connection.send(content: data, contentContext: finish ? .finalMessage : .defaultMessage, isComplete: finish,
                                 completion: .contentProcessed { _ in once.finish(true) })
        }
    }

    /// 收到包含 marker 为止,返回到 marker 为止的文本(其余留给下次)
    func read(until marker: String) async -> String {
        let needle = Data(marker.utf8)
        while true {
            if let range = received.firstRange(of: needle) {
                let text = String(decoding: received[..<range.upperBound], as: UTF8.self)
                received = Data(received[range.upperBound...])
                return text
            }
            guard await receiveChunk() else { return String(decoding: received, as: UTF8.self) }
        }
    }

    /// 收到对方关连接为止
    func readAll() async -> String {
        while await receiveChunk() {}
        defer { connection.cancel() }
        return String(decoding: received, as: UTF8.self)
    }

    func cancel() {
        connection.cancel()
    }

    /// 收一块;连接结束返回 false
    private func receiveChunk() async -> Bool {
        guard !closed else { return false }
        let chunk = await Once<(Data?, Bool)>.wait(fallback: (nil, true)) { once in
            self.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                once.finish((data, complete || error != nil))
            }
        }
        if let data = chunk.0 { received.append(data) }
        if chunk.1 { closed = true }
        return chunk.0 != nil || !chunk.1
    }
}

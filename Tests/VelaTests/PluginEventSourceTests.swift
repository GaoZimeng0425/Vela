import Foundation
import Synchronization
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

/// /events 入口接上真监听(回环随机端口)与真 EventHub;动作表用替身(插件设计 d.1、g 节第 1 步)
@Suite("PluginEventSource", .timeLimit(.minutes(1)))
struct PluginEventSourceTests {
    private static let slack = PluginProcessID(plugin: "slack", service: "watch")

    private static let routes = RouteTable(nodes: ["plugin": NodeDeclaration(produces: ["plugin.*"])], routes: [])

    private struct Rig {
        let source: PluginEventSource
        let exchange: FakeExchange
        let store: EventStore
        let clock: FakeClock
        let presence: PresenceLog
        let port: UInt16
        let token: String

        func send(_ method: String = "POST", body: String? = nil, token: String? = nil,
                  path: String = "/events") async throws -> (status: Int, body: String, retryAfter: String?) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 10)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            request.setValue("Bearer " + (token ?? self.token), forHTTPHeaderField: "Authorization")
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            return (http?.statusCode ?? 0, String(decoding: data, as: UTF8.self), http?.value(forHTTPHeaderField: "Retry-After"))
        }

        func code(_ method: String = "POST", body: String? = nil, token: String? = nil) async throws -> Int {
            try await send(method, body: body, token: token).status
        }

        /// 原始请求:挂着的 GET 与各种写法不对的请求用
        func raw(_ lines: [String], body: String = "") async throws -> RawClient {
            let client = try await RawClient.connect(port)
            await client.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8))
            return client
        }

        func hang(token: String? = nil) async throws -> RawClient {
            try await raw(["GET /events HTTP/1.1", "Host: 127.0.0.1", "Authorization: Bearer " + (token ?? self.token)])
        }
    }

    /// 读头时限默认放到 30 秒:测试是先连上再发,线程被别的测试占满超过 2 秒就会先吃到 408
    private func withRig(hub: EventHub? = nil, pollWait: Duration = .seconds(20), identifyTimeout: TimeInterval = 30,
                         _ body: (Rig) async throws -> Void) async throws {
        let store = EventStore.inMemory()
        let hub = hub ?? EventHub(store: store, routes: Self.routes)
        let exchange = FakeExchange()
        let clock = FakeClock()
        let presence = PresenceLog()
        let source = PluginEventSource(exchange: exchange, readTimeout: 30, identifyTimeout: identifyTimeout,
                                       pollWait: pollWait, now: { clock.now },
                                       presence: { presence.add($0) }) { await hub.submit($0, from: "plugin") }
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let token = source.issueToken(for: Self.slack)
        try await body(Rig(source: source, exchange: exchange, store: store, clock: clock, presence: presence,
                           port: port, token: token))
    }

    @Test("一个插件的报事堵着:最多 8 条,再来 503;别的插件照收,放开后又能收")
    func pendingPerPlugin() async throws {
        let open = Mutex(false)
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: Self.routes, preparing: { event in
            let deadline = ContinuousClock.now + .seconds(20)
            while event.type == "plugin.slack", !open.withLock({ $0 }), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return event
        })
        let source = PluginEventSource(exchange: FakeExchange(), handOverTimeout: 0.5) {
            await hub.submit($0, from: "plugin", lane: $0.type)
        }
        defer { source.stop() }
        let port = try await source.start(port: 0)
        let rig = Rig(source: source, exchange: FakeExchange(), store: store, clock: FakeClock(), presence: PresenceLog(),
                      port: port, token: source.issueToken(for: Self.slack))
        let mail = source.issueToken(for: PluginProcessID(plugin: "mail", service: "watch"))
        for index in 0..<8 {
            #expect(try await rig.send(body: report("\(index)")).body.contains("迟迟没回话"))
        }
        let ninth = try await rig.send(body: report("9"))
        #expect(ninth.status == 503 && ninth.retryAfter != nil && ninth.body.contains("还没处理完"))
        #expect(try await rig.code(body: report("1"), token: mail) == 202)
        open.withLock { $0 = true }
        #expect(await TestWaits.until(within: .seconds(10)) { (try? store.events(ofType: "plugin.slack").events.count) == 8 })
        var later = 503
        for _ in 0..<500 where later != 202 {
            try await Task.sleep(for: .milliseconds(20))
            later = try await rig.code(body: report("later"))
        }
        #expect(later == 202)
    }

    private func report(_ id: String) -> String { #"{"id":"\#(id)","content":"有人找你"}"# }

    @Test("报事 202、写进事件库(来源 plugin);同一编号第二次 200")
    func reportAndDuplicate() async throws {
        try await withRig { rig in
            #expect(rig.token.count == 43)
            #expect(try await rig.code(body: report("1")) == 202)
            #expect(try await rig.code(body: report("1")) == 200)
            let events = try rig.store.events(ofType: "plugin.*").events
            #expect(events.map(\.id) == ["slack/1"])
            #expect(events.first?.source == "plugin" && events.first?.type == "plugin.slack")
            #expect(rig.presence.all.contains(.posted(Self.slack)))
        }
    }

    @Test("方法、Host、路径、长度、令牌、正文:按顺序拦")
    func refusals() async throws {
        try await withRig { rig in
            let auth = "Authorization: Bearer " + rig.token
            let host = "Host: localhost"
            let cases: [(status: Int, lines: [String], body: String)] = [
                (405, ["OPTIONS /events HTTP/1.1", host], ""),
                (405, ["PUT /events HTTP/1.1", host, auth], ""),
                (421, ["GET /events HTTP/1.1", "Host: abc.ngrok.app", auth], ""),
                (404, ["GET /webhook/a HTTP/1.1", host, auth], ""),
                (411, ["POST /events HTTP/1.1", host, auth], ""),
                (413, ["POST /events HTTP/1.1", host, auth, "Content-Length: 1048577"], ""),
                (400, ["POST /events HTTP/1.1", host, auth, "Content-Length: 2", "Transfer-Encoding: chunked"], ""),
                (401, ["GET /events HTTP/1.1", host], ""),
                (401, ["POST /events HTTP/1.1", host, "Authorization: Bearer nope", "Content-Length: 2"], "{}"),
                (400, ["POST /events HTTP/1.1", host, auth, "Content-Length: 2"], "{}"),
            ]
            for item in cases {
                let client = try await rig.raw(item.lines, body: item.body)
                let reply = await client.readAll()
                #expect(reply.hasPrefix("HTTP/1.1 \(item.status) "), "\(item.lines) → \(reply)")
            }
            #expect(try rig.store.events(ofType: "plugin.*").events.isEmpty)
        }
    }

    @Test("连发 30 条,后 10 条 429 带 Retry-After;等够秒数再发能收")
    func rateLimit() async throws {
        try await withRig { rig in
            var statuses: [Int] = []
            var wait: String?
            for index in 0..<30 {
                let reply = try await rig.send(body: report("\(index)"))
                statuses.append(reply.status)
                if reply.status == 429 { wait = reply.retryAfter }
            }
            #expect(statuses == Array(repeating: 202, count: 20) + Array(repeating: 429, count: 10))
            let seconds = try #require(wait.flatMap(Double.init))
            rig.clock.advance(seconds)
            #expect(try await rig.code(body: report("20")) == 202)
        }
    }

    @Test("换令牌后旧的回 401,挂着的那条被断开;撤掉后新的也不认")
    func rotateToken() async throws {
        try await withRig { rig in
            let hanging = try await rig.hang()
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.contains(.holding(Self.slack)) })
            let fresh = rig.source.issueToken(for: Self.slack)
            // 挂 20 秒的那条要当场断开,不是等到点回 204
            let reply = await TestWaits.bounded(within: .seconds(10)) { await hanging.readAll() }
            #expect(reply == "")
            #expect(try await rig.code(body: report("1")) == 401)
            #expect(try await rig.code(body: report("1"), token: fresh) == 202)
            rig.source.revoke(Self.slack)
            #expect(try await rig.code(body: report("2"), token: fresh) == 401)
        }
    }

    @Test("停掉入口:挂着的那条一并收掉,报 released")
    func stopClosesHeld() async throws {
        try await withRig { rig in
            let hanging = try await rig.hang()
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.contains(.holding(Self.slack)) })
            rig.source.stop()
            let reply = await TestWaits.bounded(within: .seconds(10)) { await hanging.readAll() }
            #expect(reply == "")
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.contains(.released(Self.slack)) })
        }
    }

    @Test("限速在解析之前:不合规的正文也占名额,一口气 40 条")
    func rateLimitBeforeParse() async throws {
        try await withRig { rig in
            var statuses: [Int] = []
            for _ in 0..<42 { statuses.append(try await rig.code(body: "{}")) }
            #expect(statuses == Array(repeating: 400, count: 40) + [429, 429])
        }
    }

    @Test("限速按插件算:换令牌、多写一个进程都不多给;报事用完了结果照收")
    func rateLimitPerPlugin() async throws {
        try await withRig { rig in
            var first: [Int] = []
            for index in 0..<20 { first.append(try await rig.code(body: report("\(index)"))) }
            let second = rig.source.issueToken(for: PluginProcessID(plugin: "slack", service: "second"))
            let fromSecond = try await rig.code(body: report("a"), token: second)
            let fresh = rig.source.issueToken(for: Self.slack)
            let fromFresh = try await rig.code(body: report("b"), token: fresh)
            let result = #"{"action":"k1","ok":true,"content":"x"}"#
            let answered = try await rig.code(body: result, token: fresh)
            let other = rig.source.issueToken(for: PluginProcessID(plugin: "mail", service: "watch"))
            let fromOther = try await rig.code(body: report("c"), token: other)
            #expect(first == Array(repeating: 202, count: 20))
            #expect(fromSecond == 429 && fromFresh == 429 && answered != 429 && fromOther == 202)
        }
    }

    @Test("正文超过 128 KiB:413;421 只说只收本机的请求")
    func bodyLimit() async throws {
        try await withRig { rig in
            let client = try await rig.raw(["POST /events HTTP/1.1", "Host: 127.0.0.1",
                                            "Authorization: Bearer " + rig.token, "Content-Length: 131073"])
            let tooLong = await client.readAll()
            #expect(tooLong.hasPrefix("HTTP/1.1 413 "), "\(tooLong)")
            let foreign = try await rig.raw(["GET /events HTTP/1.1", "Host: abc.ngrok.app"])
            let reply = await foreign.readAll()
            #expect(reply.hasPrefix("HTTP/1.1 421 ") && reply.contains("只收本机的请求") && !reply.contains("triggers.json"))
        }
    }

    @Test("一把令牌同时至多 4 条没读完的请求,第 5 条 503;别的令牌照收")
    func perTokenQuota() async throws {
        try await withRig { rig in
            let head = ["POST /events HTTP/1.1", "Host: 127.0.0.1", "Authorization: Bearer " + rig.token, "Content-Length: 50"]
            var stalled: [RawClient] = []
            for _ in 0..<4 { stalled.append(try await rig.raw(head)) }
            let body = report("1")
            // 前 4 条什么时候算进名额看不见:第 5 条还收得下就隔一会儿再试,至多 10 秒
            var reply = ""
            for _ in 0..<20 where !reply.hasPrefix("HTTP/1.1 503 ") {
                try await Task.sleep(for: .milliseconds(500))
                let fifth = try await rig.raw(Array(head.dropLast()) + ["Content-Length: \(body.utf8.count)"], body: body)
                reply = await fifth.readAll()
            }
            #expect(reply.hasPrefix("HTTP/1.1 503 ") && reply.contains("Retry-After: 5"), "\(reply)")
            let other = rig.source.issueToken(for: PluginProcessID(plugin: "other", service: "s"))
            #expect(try await rig.code(body: report("1"), token: other) == 202)
            stalled.forEach { $0.cancel() }
        }
    }

    @Test("认不出的连接另算一池:不挤占别人,2 秒没读完就断")
    func anonymousPool() async throws {
        try await withRig(identifyTimeout: PluginEventSource.identifyTimeout) { rig in
            var silent: [RawClient] = []
            for _ in 0..<12 { silent.append(try await RawClient.connect(rig.port)) }
            #expect(try await rig.code(body: report("1")) == 202)
            let first = silent[0]
            let reply = await TestWaits.bounded(within: .seconds(10)) { await first.readAll() }
            #expect(reply?.hasPrefix("HTTP/1.1 408 ") == true)
            silent.forEach { $0.cancel() }
        }
    }

    @Test("事件库写不进:503 带 Retry-After")
    func unavailable() async throws {
        try await withRig(hub: EventHub(unavailable: "坏了")) { rig in
            let reply = try await rig.send(body: report("1"))
            #expect(reply.status == 503 && reply.retryAfter == "5")
        }
    }

    @Test("有动作:GET 马上回 200;没有:到时限回 204")
    func takeJob() async throws {
        try await withRig(pollWait: .milliseconds(200)) { rig in
            #expect(try await rig.code("GET") == 204)
            await rig.exchange.add(PluginJob(number: "k1", name: "rename_file",
                                             arguments: Data(#"{"name":"a.pdf","size":9007199254740993}"#.utf8)))
            let reply = try await rig.send("GET")
            #expect(reply.status == 200)
            #expect(reply.body == #"{"action":"k1","name":"rename_file","arguments":{"name":"a.pdf","size":9007199254740993}}"#)
        }
    }

    @Test("回结果:交给它的 202、再来 200;没有这件 400")
    func reportResult() async throws {
        try await withRig { rig in
            await rig.exchange.expect("k1")
            let done = #"{"action":"k1","ok":true,"content":"好了"}"#
            let first = try await rig.code(body: done)
            let again = try await rig.code(body: done)
            let unknown = try await rig.code(body: #"{"action":"zz","ok":true,"content":"好了"}"#)
            #expect(first == 202 && again == 200 && unknown == 400)
            #expect(await rig.exchange.reports == ["slack/k1/true/好了", "slack/k1/true/好了"])
        }
    }

    @Test("一把令牌只挂一条:第二条 429;对方断开后不再占位")
    func oneHeldPerToken() async throws {
        try await withRig { rig in
            let first = try await rig.hang()
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.contains(.holding(Self.slack)) })
            let second = try await rig.send("GET")
            #expect(second.status == 429 && second.retryAfter == "5")
            first.cancel()
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.contains(.released(Self.slack)) })
            let third = try await rig.hang()
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.filter { $0 == .holding(Self.slack) }.count == 2 })
            third.cancel()
        }
    }

    @Test("8 条 GET 挂着时 POST 照收")
    func heldDoNotTakeSlots() async throws {
        try await withRig { rig in
            var clients: [RawClient] = []
            for index in 0..<LocalHTTPIntake.maxConnections {
                let token = rig.source.issueToken(for: PluginProcessID(plugin: "p\(index)", service: "s"))
                clients.append(try await rig.hang(token: token))
            }
            #expect(await TestWaits.until(within: .seconds(10)) { rig.presence.all.count == LocalHTTPIntake.maxConnections })
            #expect(try await rig.code(body: report("1")) == 202)
            clients.forEach { $0.cancel() }
        }
    }
}

/// 动作表的替身:排着的给出去,没有就等到时限或被取消
private actor FakeExchange: PluginActionExchange {
    private var jobs: [PluginJob] = []
    private var expected: Set<String> = []
    private var done: Set<String> = []
    private(set) var reports: [String] = []

    func add(_ job: PluginJob) { jobs.append(job) }
    func expect(_ number: String) { expected.insert(number) }

    func next(for process: PluginProcessID, waiting: Duration) async -> PluginJob? {
        let deadline = ContinuousClock.now + waiting
        while jobs.isEmpty, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return jobs.isEmpty || Task.isCancelled ? nil : jobs.removeFirst()
    }

    func report(_ number: String, from process: PluginProcessID, ok: Bool, content: String) -> IntakeOutcome? {
        guard expected.contains(number) else { return nil }
        reports.append("\(process.plugin)/\(number)/\(ok)/\(content)")
        guard done.insert(number).inserted else { return .duplicate }
        return .recorded(SubscriberEvent(SourceEvent(id: number, type: "outcome.completed.slack.reply"), source: "plugin",
                                         seq: 1, recordedAt: 0, hops: 1, rootSeq: 1))
    }
}

private final class FakeClock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
}

private final class PresenceLog: Sendable {
    private let entries = Mutex<[PluginPresence]>([])
    var all: [PluginPresence] { entries.withLock { $0 } }
    func add(_ presence: PluginPresence) { entries.withLock { $0.append(presence) } }
}

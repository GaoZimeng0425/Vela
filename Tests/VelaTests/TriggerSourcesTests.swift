import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import EventCore
@testable import Vela

/// 入口在组装根的接线:两份配置只经重载队列进来、按指纹判断真变了,换给入口源(第 6 节第 8 步)。
/// 等的都是确定信号(换完配置、开始监听、消息列表提示、回包);等不到时由 TestWaits 到上限(默认 5 秒)报红,不挂住
@Suite("TriggerSources", .timeLimit(.minutes(5)))
struct TriggerSourcesTests {
    private let secret = WebhookRequestTests.secret

    /// 一个装着两份配置的临时目录、真 EventHub 与接好的 TriggerSources;观测点都转成流
    private struct Rig {
        let dir: URL
        let store: EventStore
        let sources: TriggerSources
        let applied: AsyncStream<TriggerConfig>
        let listening: AsyncStream<UInt16>
        let messages: AsyncStream<String>
    }

    private func config(hosts: [String], names: [String] = ["ci"]) -> String {
        let list = hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        let hooks = names.map { #"{"name": "\#($0)", "instruction": "看构建", "secret": "\#(secret)"}"# }.joined(separator: ", ")
        return #"{"hosts": [\#(list)], "webhooks": [\#(hooks)]}"#
    }

    /// 用户路由表:webhook 入口只声明、只路由列出的名字(内建表是 webhook.* 一把抓)
    private func routesFor(_ names: [String]) -> RouteTable {
        var table = BuiltinRoutes.table
        table.nodes[TriggerConfig.webhookEntry] = NodeDeclaration(produces: names.map { "webhook.\($0)" })
        table.routes.removeAll { $0.from == "webhook.*" }
        table.routes += names.map { Route(from: "webhook.\($0)", to: TaskRouteRules.mainNodeID) }
        return table
    }

    private func writeRoutes(_ table: RouteTable, in dir: URL) throws {
        try JSONEncoder().encode(table).write(to: dir.appendingPathComponent("routes.json"), options: .atomic)
    }

    /// 原子换掉 triggers.json:临时文件建时即 600,再改名(不会有一刻是 644)
    private func writeTriggers(_ text: String, in dir: URL) throws {
        let temp = dir.appendingPathComponent(".triggers-\(UUID().uuidString).tmp")
        #expect(FileManager.default.createFile(atPath: temp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]))
        #expect(rename(temp.path, dir.appendingPathComponent("triggers.json").path) == 0)
    }

    @MainActor
    private func makeRig(hosts: [String], routes table: RouteTable? = nil, port: @escaping @Sendable (TriggerConfig) -> UInt16 = { _ in 0 }) throws -> Rig {
        let dir = TestTempRoot.url.appendingPathComponent("vela-triggers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try writeTriggers(config(hosts: hosts), in: dir)
        if let table { try writeRoutes(table, in: dir) }
        let routes = RouteTableLoader(seeding: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: dir.appendingPathComponent("triggers.json"))
        let startup = reloader.reloadRoutes()
        #expect(startup.triggers?.origin == .file)
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: routes.current)
        let (applied, appliedSink) = AsyncStream.makeStream(of: TriggerConfig.self)
        let (listening, listeningSink) = AsyncStream.makeStream(of: UInt16.self)
        let (messages, messageSink) = AsyncStream.makeStream(of: String.self)
        let sources = TriggerSources(reloader: reloader, hub: hub,
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { messageSink.yield($0) }),
                                     stateURL: nil, port: port,
                                     onApplied: { appliedSink.yield($0) }, onListening: { listeningSink.yield($0) })
        return Rig(dir: dir, store: store, sources: sources, applied: applied, listening: listening, messages: messages)
    }

    /// 签好名的整条请求(Host 自定)
    private func request(host: String, name: String = "ci") -> Data {
        let body = Data("{}".utf8)
        let lines = ["POST /webhook/\(name) HTTP/1.1", "Host: \(host)", "Content-Length: \(body.count)",
                     "X-Vela-Delivery: \(UUID().uuidString)",
                     "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: secret))"]
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    private func send(_ port: UInt16, host: String, name: String = "ci") async throws -> String {
        let client = try await RawClient.connect(port)
        await client.send(request(host: host, name: name))
        return await client.readAll()
    }

    @Test("热重载换 hosts:改 triggers.json 之前隧道域名 421,改完(经目录监视、指纹变了)202 且事件进日志库")
    func hostsHotReload() async throws {
        let rig = try await makeRig(hosts: [])
        defer {
            await rig.sources.stop()
            try? FileManager.default.removeItem(at: rig.dir)
        }
        var applied = rig.applied.makeAsyncIterator()
        var listening = rig.listening.makeAsyncIterator()
        await rig.sources.startWatching()
        rig.sources.start()
        let first = try #require(await TestWaits.bounded { await applied.next() } ?? nil)
        #expect(first.hosts.isEmpty && first.webhooks.map(\.name) == ["ci"])
        let port = try #require(await TestWaits.bounded { await listening.next() } ?? nil)
        #expect(try await send(port, host: "hook.example.com").hasPrefix("HTTP/1.1 421 "))

        try writeTriggers(config(hosts: ["hook.example.com"]), in: rig.dir)
        let second = try #require(await TestWaits.bounded { await applied.next() } ?? nil)
        #expect(second.hosts == ["hook.example.com"])
        #expect(try await send(port, host: "hook.example.com").hasPrefix("HTTP/1.1 202 "))
        #expect(try rig.store.events(ofType: "webhook.*").events.map(\.type) == ["webhook.ci"])
    }

    @MainActor
    private func sources(in dir: URL, sync: RouteSync? = nil, stateURL: URL? = nil,
                         problem: @escaping @Sendable (EventCoreProblem) -> Void = { _ in }) -> TriggerSources {
        let dormant = sync?.dormant(BuiltinRoutes.workerKinds) ?? []
        let routes = RouteTableLoader(userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.routeRules(for: .empty, dormant: dormant).all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: dir.appendingPathComponent("triggers.json"), sync: sync)
        let startup = reloader.reloadRoutes()
        let sources = TriggerSources(reloader: reloader, hub: EventHub(store: EventStore.inMemory(), routes: routes.current),
                                     notices: .init(routeLoad: { _ in }, problem: problem, message: { _ in }),
                                     stateURL: stateURL, port: { _ in 0 })
        sources.report(startup)
        return sources
    }

    private func folder() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-triggers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("路由表停用时启动:定时没读进来,原有的运行记录不清")
    func disabledTableKeepsScheduleState() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateURL = dir.appendingPathComponent("schedule-state.json")
        await MainActor.run {
            let item = ScheduleTrigger(name: "brief", title: nil, instruction: "做事", spec: .every(minutes: 30))
            ScheduleState(url: stateURL).sync([item], now: Date())
        }
        try Data("{".utf8).write(to: dir.appendingPathComponent("routes.json"))
        let sources = await sources(in: dir, stateURL: stateURL)
        sources.start()
        #expect(await TestWaits.untilOnMain { sources.scheduleSnapshot().history["dream"] != nil })
        #expect(await sources.scheduleSnapshot().history["brief"] != nil)
        await sources.stop()
    }

    @Test("入口指给了配置没读进来的身份:说出来这件事没人处理")
    func routeToUnloadedAgentIsReported() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("agents"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: dir.appendingPathComponent("agents/broken.json"))
        var table = BuiltinRoutes.table
        table.nodes["broken"] = NodeDeclaration(consumes: ["schedule.brief"])
        table.routes.append(Route(from: "schedule.brief", to: "broken"))
        try writeRoutes(table, in: dir)
        let (problems, sink) = AsyncStream.makeStream(of: String.self)
        let sources = await sources(in: dir, sync: RouteSync(home: dir)) { sink.yield($0.message) }
        var next = problems.makeAsyncIterator()
        let text = try #require(await TestWaits.bounded { await next.next() } ?? nil)
        #expect(text.contains("schedule.brief") && text.contains("broken"))
        await sources.stop()
    }

    @Test("端口被占:不换端口,消息列表提示到设置里换端口")
    func portInUse() async throws {
        let occupant = WebhookSource { _ in .refused }
        let taken = try await occupant.start(port: 0)
        defer { occupant.stop() }
        let rig = try await makeRig(hosts: [], port: { _ in taken })
        defer {
            await rig.sources.stop()
            try? FileManager.default.removeItem(at: rig.dir)
        }
        var messages = rig.messages.makeAsyncIterator()
        rig.sources.start()
        let text = try #require(await TestWaits.bounded { await messages.next() } ?? nil)
        #expect(text == "Webhook 端口 \(TriggerConfig.defaultPort) 被占用,在设置的「Webhook 与定时」里换一个端口")
    }

    /// 等新入口生效靠观测点流;到上限(默认 5 秒)循环结束并记一条失败,随后的请求不会 202
    @Test("同时改 routes.json(加声明与路由)和 triggers.json(加 webhook):新名字的第一个请求就按新表收下",
          .timeLimit(.minutes(5)))
    func routesAndTriggersTogether() async throws {
        let rig = try await makeRig(hosts: [], routes: routesFor(["ci"]))
        defer {
            await rig.sources.stop()
            try? FileManager.default.removeItem(at: rig.dir)
        }
        var applied = rig.applied.makeAsyncIterator()
        var listening = rig.listening.makeAsyncIterator()
        await rig.sources.startWatching()
        rig.sources.start()
        #expect(try #require(await TestWaits.bounded { await applied.next() } ?? nil).webhooks.map(\.name) == ["ci"])
        let port = try #require(await TestWaits.bounded { await listening.next() } ?? nil)

        try writeRoutes(routesFor(["ci", "deploy"]), in: rig.dir)
        try writeTriggers(config(hosts: [], names: ["ci", "deploy"]), in: rig.dir)
        // 排到新入口那一项为止;一直等不到(实现退化)时到上限报红,不再挂住
        _ = await TestWaits.bounded {
            while let next = await applied.next(), !next.webhooks.contains(where: { $0.name == "deploy" }) {}
        }
        #expect(try await send(port, host: "127.0.0.1", name: "deploy").hasPrefix("HTTP/1.1 202 "))
        let events = try rig.store.events(ofType: "webhook.*").events
        #expect(events.map(\.type) == ["webhook.deploy"])
    }
}

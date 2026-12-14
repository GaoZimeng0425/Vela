import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// 入口在组装根的接线:两份配置只经重载队列进来、按指纹判断真变了,换给入口源(第 6 节第 8 步)。
/// 等的都是确定信号(换完配置、开始监听、消息列表提示、回包);Suite 一分钟时限兜底,被取消的等待立即结束并记失败
@Suite("TriggerSources", .timeLimit(.minutes(1)))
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

    private func config(hosts: [String]) -> String {
        let list = hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        return #"{"hosts": [\#(list)], "webhooks": [{"name": "ci", "instruction": "看构建", "secret": "\#(secret)"}]}"#
    }

    /// 原子换掉 triggers.json:临时文件建时即 600,再改名(不会有一刻是 644)
    private func writeTriggers(_ text: String, in dir: URL) throws {
        let temp = dir.appendingPathComponent(".triggers-\(UUID().uuidString).tmp")
        #expect(FileManager.default.createFile(atPath: temp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]))
        #expect(rename(temp.path, dir.appendingPathComponent("triggers.json").path) == 0)
    }

    @MainActor
    private func makeRig(hosts: [String], port: @escaping @Sendable (TriggerConfig) -> UInt16 = { _ in 0 }) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-triggers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try writeTriggers(config(hosts: hosts), in: dir)
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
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
                                     stateURL: nil, port: port)
        sources.onApplied = { appliedSink.yield($0) }
        sources.onListening = { listeningSink.yield($0) }
        return Rig(dir: dir, store: store, sources: sources, applied: applied, listening: listening, messages: messages)
    }

    /// 签好名的整条请求(Host 自定)
    private func request(host: String) -> Data {
        let body = Data("{}".utf8)
        let lines = ["POST /webhook/ci HTTP/1.1", "Host: \(host)", "Content-Length: \(body.count)",
                     "X-Vela-Delivery: \(UUID().uuidString)",
                     "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: secret))"]
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    private func send(_ port: UInt16, host: String) async throws -> String {
        let client = try await RawClient.connect(port)
        await client.send(request(host: host))
        return await client.readAll()
    }

    @Test("热重载换 hosts:改 triggers.json 之前隧道域名 421,改完(经目录监视、指纹变了)202 且事件进日志库")
    func hostsHotReload() async throws {
        let rig = try await makeRig(hosts: [])
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        var applied = rig.applied.makeAsyncIterator()
        var listening = rig.listening.makeAsyncIterator()
        await rig.sources.startWatching()
        rig.sources.start()
        let first = try #require(await applied.next())
        #expect(first.hosts.isEmpty && first.webhooks.map(\.name) == ["ci"])
        let port = try #require(await listening.next())
        #expect(try await send(port, host: "hook.example.com").hasPrefix("HTTP/1.1 421 "))

        try writeTriggers(config(hosts: ["hook.example.com"]), in: rig.dir)
        let second = try #require(await applied.next())
        #expect(second.hosts == ["hook.example.com"])
        #expect(try await send(port, host: "hook.example.com").hasPrefix("HTTP/1.1 202 "))
        #expect(try rig.store.events(ofType: "webhook.*").events.map(\.type) == ["webhook.ci"])
        await rig.sources.stop()
    }

    @Test("端口被占:不换端口,消息列表提示改 triggers.json 的 port")
    func portInUse() async throws {
        let occupant = WebhookSource { _ in .refused }
        let taken = try await occupant.start(port: 0)
        defer { occupant.stop() }
        let rig = try await makeRig(hosts: [], port: { _ in taken })
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        var messages = rig.messages.makeAsyncIterator()
        rig.sources.start()
        let text = try #require(await messages.next())
        #expect(text == "Webhook 端口 \(TriggerConfig.defaultPort) 被占用,改 triggers.json 的 port")
        await rig.sources.stop()
    }
}

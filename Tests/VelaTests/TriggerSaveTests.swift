import Darwin
import Foundation
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

/// 设置页保存入口配置(ADR-0035):写出来的文件文本,与三层保存路径——文件、路由表接不接得住、换给入口源
@Suite("TriggerSave", .timeLimit(.minutes(1)))
struct TriggerSaveTests {
    private let secret = WebhookRequestTests.secret
    /// 什么都接得住的入口
    private func admitAll(_: TriggerConfig) -> [String] { [] }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-trigger-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func permissions(of url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    private var hook: WebhookTrigger {
        WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: secret)
    }

    private var brief: ScheduleTrigger {
        ScheduleTrigger(name: "brief", title: nil, instruction: "整理日程", spec: .daily(hour: 9, minute: 0, weekdays: []))
    }

    /// 把一份配置原子写成 600 的文件(同手改后存盘)
    private func write(_ config: TriggerConfig, to url: URL) throws {
        try RegularFile.write(try TriggerConfig.fileData(config), to: url)
    }

    @Test("写成文件的文本读回来是同一份;可省的不写,两个清单总在")
    func fileText() throws {
        let config = TriggerConfig(
            port: 5000, hosts: ["hook.example.com"],
            webhooks: [WebhookTrigger(name: "ci", title: "持续集成", instruction: "看构建\n第二行", secret: secret),
                       WebhookTrigger(name: "deploy", title: nil, instruction: "看部署", secret: secret)],
            schedules: [brief,
                        ScheduleTrigger(name: "inbox", title: nil, instruction: "看收件箱", spec: .every(minutes: 30)),
                        ScheduleTrigger(name: "nightly", title: nil, instruction: "巡检", spec: .every(minutes: 120)),
                        ScheduleTrigger(name: "weekdays", title: nil, instruction: "简报",
                                        spec: .daily(hour: 18, minute: 30, weekdays: [5, 1, 3]))])
        let text = String(decoding: try TriggerConfig.fileData(config), as: UTF8.self)
        guard case .success(let parsed) = TriggerConfig.parse(Data(text.utf8)) else {
            Issue.record("写出来的文本读不回来(共 \(text.count) 个字符;里面有密钥,不回显)")
            return
        }
        #expect(parsed == config)
        // 能整除小时的写成 h;选了周几的写 at 加 weekdays
        #expect(text.contains("2h") && !text.contains("120m") && text.contains("weekdays"))
        #expect(TriggerConfig.fileProblems(config).isEmpty)

        // 空配置只写两个空清单:端口、域名、标题、周几这些可省的都不出现
        let empty = String(decoding: try TriggerConfig.fileData(.empty), as: UTF8.self)
        #expect(empty.contains(#""webhooks""#) && empty.contains(#""schedules""#))
        for omitted in ["port", "hosts", "title", "weekdays", "at", "every"] {
            #expect(!empty.contains(omitted), "\(omitted) 不该写进空配置")
        }
        #expect(TriggerConfig.parse(Data(empty.utf8)) == .success(.empty))
    }

    @Test("写成文件、读回来有问题就在这里报:与解析同一套话")
    func fileProblems() {
        var config = TriggerConfig.empty
        config.port = 80
        #expect(TriggerConfig.fileProblems(config) == [TriggerConfig.portProblem])
        config.port = TriggerConfig.defaultPort
        config.webhooks = [WebhookTrigger(name: "Bad Name", title: nil, instruction: "看", secret: "short")]
        let problems = TriggerConfig.fileProblems(config)
        #expect(problems.count == 2)
        #expect(problems.contains { $0.hasPrefix("webhooks[0] 的 name ") })
        #expect(problems.contains { $0.hasPrefix("webhooks[0] 的 secret ") })
    }

    @Test("保存:写成只有自己能读写的文件,重读是同一份;校验不过的不写")
    func loaderSaves() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("triggers.json")
        let loader = TriggerConfigLoader(url: url)
        var config = TriggerConfig.empty
        config.webhooks = [hook]
        try loader.save(config)
        let written = try Data(contentsOf: url)
        #expect(try permissions(of: url) == 0o600)
        let load = loader.reload(admitting: admitAll)
        #expect(load.origin == .file && load.config == config)
        // 临时文件改名成它,目录里不留尾巴
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["triggers.json"])

        var bad = config
        bad.port = 1
        #expect(throws: TriggerConfigSaveError.refused([TriggerConfig.portProblem])) { try loader.save(bad) }
        #expect(try Data(contentsOf: url) == written)
        #expect(loader.current == config)
    }

    @Test("符号链接:写到它指向的文件,链接自己留着")
    func savesThroughSymlink() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dotfiles = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let real = dotfiles.appendingPathComponent("triggers.json")
        try write(.empty, to: real)
        let link = dir.appendingPathComponent("triggers.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        var config = TriggerConfig.empty
        config.webhooks = [hook]
        try TriggerConfigLoader(url: link).save(config)
        let kind = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        #expect(kind == .typeSymbolicLink)
        #expect(TriggerConfig.parse(try Data(contentsOf: real)) == .success(config))
        #expect(try permissions(of: real) == 0o600)
        #expect(TriggerConfigLoader(url: link).reload(admitting: admitAll).origin == .file)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dotfiles.path) == ["triggers.json"])
    }

    @Test("写不进(目录只读):带回原因,不留下半个文件")
    func unwritable() throws {
        let dir = try tempDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("triggers.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        do {
            try TriggerConfigLoader(url: url).save(.empty)
            Issue.record("只读的目录居然写进去了")
        } catch let error as TriggerConfigSaveError {
            guard case .unwritable(let reason) = error else {
                Issue.record("只读的目录报的不是「写不进」:\(error)")
                return
            }
            #expect(reason.contains("Permission denied"))
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("路由表接不住就不写、问题带回去;接得住才写,写完立刻重读,随后监视器的动静不再读一遍")
    func reloaderSaves() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let file = dir.appendingPathComponent("triggers.json")
        let reloader = TriggerRouteReloader(routes: routes, triggers: TriggerConfigLoader(url: file))
        var withoutSchedule = BuiltinRoutes.table
        withoutSchedule.routes.removeAll { $0.from == "schedule.*" }
        try JSONEncoder().encode(withoutSchedule).write(to: dir.appendingPathComponent("routes.json"), options: .atomic)
        _ = reloader.reloadRoutes()

        var config = TriggerConfig.empty
        config.schedules = [brief]
        let refused = TriggerConfigSaveError.refused(["新入口 schedule.brief 在你的 routes.json 里没有去处,先给它加路由"])
        #expect(reloader.save(config) == .failure(refused))
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try JSONEncoder().encode(BuiltinRoutes.table).write(to: dir.appendingPathComponent("routes.json"), options: .atomic)
        _ = reloader.reloadRoutes()
        guard case .success(let outcome) = reloader.save(config) else {
            Issue.record("接得住的没存上")
            return
        }
        #expect(outcome.triggers?.origin == .file && reloader.triggers.current == config)
        #expect(reloader.unroutedProblems.isEmpty)
        #expect(try permissions(of: file) == 0o600)
        // 保存时读过、记了指纹:监视器随后那一下看出没变
        #expect(reloader.reloadIfChanged() == nil)
        // 规则已按新清单:再把 schedule.* 的去处删掉的路由表不合格
        try JSONEncoder().encode(withoutSchedule).write(to: dir.appendingPathComponent("routes.json"), options: .atomic)
        #expect(reloader.reloadRoutes().routes?.origin == .previous)
    }

    @Test("启动时清掉上次写到一半的临时文件:只认写文件时起的那种名字")
    func removesLeftovers() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let leftover = dir.appendingPathComponent(".triggers.json.\(UUID().uuidString).tmp")
        let unrelated = dir.appendingPathComponent("triggers.json.backup")
        for url in [leftover, unrelated] { try Data("x".utf8).write(to: url) }
        _ = TriggerRouteReloader.make(routes: RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: nil),
                                       triggersURL: dir.appendingPathComponent("triggers.json"))
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    // MARK: - 换给入口源,与页面的数据

    /// 数换入口做了几次(回调在入口源的队列上)
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int { lock.withLock { count } }

        func increment() { lock.withLock { count += 1 } }
    }

    /// 一个装着两份配置的临时目录、真 EventHub 与接好的 TriggerSources(装法同 TriggerSourcesTests),外带页面的数据
    private struct Rig {
        let dir: URL
        let sources: TriggerSources
        let model: TriggerSettingsModel
        let applied: AsyncStream<TriggerConfig>
        let listening: AsyncStream<UInt16>
        let appliedCount: Counter
    }

    /// 用户路由表:webhook 入口只声明、只路由列出的名字(内建表是 webhook.* 一把抓)
    private func routesFor(_ names: [String]) -> RouteTable {
        var table = BuiltinRoutes.table
        table.nodes[TriggerConfig.webhookEntry] = NodeDeclaration(produces: names.map { "webhook.\($0)" })
        table.routes.removeAll { $0.from == "webhook.*" }
        table.routes += names.map { Route(from: "webhook.\($0)", to: TaskRouteRules.mainNodeID) }
        return table
    }

    @MainActor
    private func makeRig(routes table: RouteTable? = nil, holdApplied: (@Sendable (Int) -> Void)? = nil) throws -> Rig {
        let dir = try tempDir()
        var initial = TriggerConfig.empty
        initial.webhooks = [hook]
        try write(initial, to: dir.appendingPathComponent("triggers.json"))
        if let table { try JSONEncoder().encode(table).write(to: dir.appendingPathComponent("routes.json"), options: .atomic) }
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: dir.appendingPathComponent("triggers.json"))
        let startup = reloader.reloadRoutes()
        let hub = EventHub(store: .inMemory(), routes: routes.current)
        let (applied, appliedSink) = AsyncStream.makeStream(of: TriggerConfig.self)
        let (listening, listeningSink) = AsyncStream.makeStream(of: UInt16.self)
        let appliedCount = Counter()
        let sources = TriggerSources(reloader: reloader, hub: hub,
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }),
                                     stateURL: nil, port: { _ in 0 },
                                     onApplied: {
                                         appliedCount.increment()
                                         holdApplied?(appliedCount.value)
                                         appliedSink.yield($0)
                                     },
                                     onListening: { listeningSink.yield($0) })
        // 页面的数据先于启动那一次 report 建好并接上观察点
        let model = TriggerSettingsModel.live(triggers: sources)
        sources.report(startup)
        return Rig(dir: dir, sources: sources, model: model, applied: applied, listening: listening, appliedCount: appliedCount)
    }

    /// 签好名的一条请求(Host 是本机)
    private func send(_ port: UInt16, name: String) async throws -> String {
        let body = Data("{}".utf8)
        let lines = ["POST /webhook/\(name) HTTP/1.1", "Host: 127.0.0.1", "Content-Length: \(body.count)",
                     "X-Vela-Delivery: \(UUID().uuidString)",
                     "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: secret))"]
        let client = try await RawClient.connect(port)
        await client.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body)
        return await client.readAll()
    }

    @Test("页面数据:启动那一次的结果进得来;保存后立刻换给入口源;外面手改跟着变;路由表本来就窄时,它不认的 Webhook 存不进去")
    func modelSaves() async throws {
        let rig = try await makeRig()
        defer {
            await rig.sources.stop()
            try? FileManager.default.removeItem(at: rig.dir)
        }
        var applied = rig.applied.makeAsyncIterator()
        var listening = rig.listening.makeAsyncIterator()
        await rig.sources.startWatching()
        rig.sources.start()
        let first = try #require(await TestWaits.bounded { await applied.next() } ?? nil)
        #expect(first.webhooks.map(\.name) == ["ci"])
        let port = try #require(await TestWaits.bounded { await listening.next() } ?? nil)
        await TestWaits.untilOnMain { rig.model.config.webhooks.map(\.name) == ["ci"] }
        let clean = await rig.model.problems
        #expect(clean.isEmpty)

        var config = first
        config.webhooks.append(WebhookTrigger(name: "deploy", title: nil, instruction: "看部署", secret: secret))
        guard case .success(let load) = await rig.model.save(config) else {
            Issue.record("接得住的没存上")
            return
        }
        let shown = await rig.model.config
        #expect(load.origin == .file && shown == config)
        // 返回时换入口已经做完(启动那一次之外只换过这一次)。这里不等、直接数,但靠时序也过得去:
        // 真盯住「没换完不返回」的是下面 saveWaitsForApply 那条
        #expect(rig.appliedCount.value == 2)
        // 新名字的第一个请求就收下
        #expect(try await send(port, name: "deploy").hasPrefix("HTTP/1.1 202 "))
        let file = rig.dir.appendingPathComponent("triggers.json")
        #expect(TriggerConfig.parse(try Data(contentsOf: file)) == .success(config))
        #expect(try permissions(of: file) == 0o600)

        // 外面手改:页面跟着变
        var edited = config
        edited.hosts = ["hook.example.com"]
        try write(edited, to: file)
        await TestWaits.untilOnMain { rig.model.config == edited }

        // 另一台的路由表本来就只认 ci:想加一个它不认的 Webhook,保存被拦下,文件与页面都不动
        let strict = try await makeRig(routes: routesFor(["ci"]))
        defer {
            await strict.sources.stop()
            try? FileManager.default.removeItem(at: strict.dir)
        }
        var more = TriggerConfig.empty
        more.webhooks = [hook, WebhookTrigger(name: "deploy", title: nil, instruction: "看部署", secret: secret)]
        let strictFile = strict.dir.appendingPathComponent("triggers.json")
        let before = try Data(contentsOf: strictFile)
        guard case .failure(let error) = await strict.model.save(more) else {
            Issue.record("接不住的居然存上了")
            return
        }
        #expect(!error.texts.isEmpty && error.texts.allSatisfy { $0.contains("webhook.deploy") && $0.contains("routes.json") })
        #expect(try Data(contentsOf: strictFile) == before)
        let untouched = await strict.model.config
        #expect(untouched.webhooks.map(\.name) == ["ci"])
    }

    /// 这条盯着一个容易退化的保证:保存返回时换入口已经做完。把保存那一次的换入口停在半路,
    /// 保存要是没等它,半秒内就返回了(对照过:撤掉等待的写法,这条每遍都红)
    @Test("保存要等换入口做完才返回:换入口被别的事占着的时候,保存跟着等,不先返回")
    func saveWaitsForApply() async throws {
        let gate = DispatchSemaphore(value: 0)
        let (entered, enteredSink) = AsyncStream.makeStream(of: Void.self)
        let rig = try await makeRig { call in
            // 第二次换入口是保存那一次:停在这里,等测试放行
            guard call == 2 else { return }
            enteredSink.yield()
            gate.wait()
        }
        defer {
            gate.signal()
            await rig.sources.stop()
            try? FileManager.default.removeItem(at: rig.dir)
        }
        var applied = rig.applied.makeAsyncIterator()
        var listening = rig.listening.makeAsyncIterator()
        await rig.sources.startWatching()
        rig.sources.start()
        let first = try #require(await TestWaits.bounded { await applied.next() } ?? nil)
        _ = try #require(await TestWaits.bounded { await listening.next() } ?? nil)

        var config = first
        config.hosts = ["hook.example.com"]
        let returned = Counter()
        let model = rig.model
        let saving = Task {
            _ = await model.save(config)
            returned.increment()
        }
        // 等到换入口停住,再给保存半秒:这半秒里它就返回了,说明没等换入口
        var enteredIterator = entered.makeAsyncIterator()
        let stopped: Void? = await TestWaits.bounded { await enteredIterator.next() } ?? nil
        #expect(stopped != nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(returned.value == 0, "换入口还没做完,保存就返回了")
        gate.signal()
        // 带上限地等:实现要是退化成真死锁,到上限报红,不挂过套件的时限
        _ = await TestWaits.value(saving)
        #expect(returned.value == 1 && rig.appliedCount.value == 2)
    }
}

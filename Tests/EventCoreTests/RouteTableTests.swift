import Foundation
import Testing
import TestWaits
@testable import EventCore

/// 路由表(ADR-0023 第 2、7、8 条):类型模式、JSON 形状、校验、加载器与热重载。
@Suite("RouteTable", .timeLimit(.minutes(1)))
struct RouteTableTests {
    // MARK: - 类型模式

    @Test("类型模式:精确、通配跨段、不命中前缀本身")
    func typePattern() {
        #expect(TypePattern.matches("task.*", type: "task.desktop"))
        #expect(TypePattern.matches("task.*", type: "task.desktop.notice"))
        #expect(!TypePattern.matches("task.*", type: "task"))
        #expect(!TypePattern.matches("task.*", type: "tasks.x"))
        #expect(TypePattern.matches("input.typed", type: "input.typed"))
        #expect(!TypePattern.matches("input.typed", type: "input.typed.x"))
        #expect(TypePattern.overlaps("task.*", "task.desktop.*"))
        #expect(TypePattern.overlaps("task.desktop", "task.*"))
        #expect(!TypePattern.overlaps("task.*", "input.*"))
        #expect(TypePattern.covers("task.*", "task.desktop.*"))
        #expect(!TypePattern.covers("task.desktop.*", "task.*"))
        #expect(!TypePattern.covers("task.desktop", "task.*"))
        #expect(TypePattern.isValid("a.b") && TypePattern.isValid("a.*"))
        #expect(!TypePattern.isValid("*") && !TypePattern.isValid("a.*.b") && !TypePattern.isValid("a..b") && !TypePattern.isValid("a*"))
    }

    @Test("JSON 形状:nodes / routes、consumes / produces、from / to / source;缺段按空")
    func jsonShape() throws {
        let json = #"""
        {"nodes": {"keyboard": {"produces": ["input.typed"]}, "main": {"consumes": ["input.*"]}},
         "routes": [{"from": "input.typed", "to": "main", "source": "keyboard"}]}
        """#
        let table = try JSONDecoder().decode(RouteTable.self, from: Data(json.utf8))
        #expect(table.nodes["keyboard"] == NodeDeclaration(produces: ["input.typed"]))
        #expect(table.nodes["main"]?.consumes == ["input.*"])
        #expect(table.routes == [Route(from: "input.typed", to: "main", source: "keyboard")])
        #expect(try JSONDecoder().decode(RouteTable.self, from: Data("{}".utf8)) == .empty)
        #expect(table.targets(forType: "input.typed", source: "keyboard") == ["main"])
        #expect(table.targets(forType: "input.typed", source: "voice").isEmpty)
    }

    // MARK: - 校验

    /// 一份合法的小表:打字 → 主 Agent → 干活 → 结果回主 Agent(本身成环)
    private var sample: RouteTable {
        RouteTable(nodes: [
            "keyboard": NodeDeclaration(produces: ["input.typed"]),
            "main": NodeDeclaration(consumes: ["input.*", "task.completed"], produces: ["task.desktop"]),
            "desktop": NodeDeclaration(consumes: ["task.desktop"], produces: ["task.completed"]),
        ], routes: [
            Route(from: "input.typed", to: "main"),
            Route(from: "task.desktop", to: "desktop"),
            Route(from: "task.completed", to: "main"),
        ])
    }

    private func errors(_ table: RouteTable, rules: [RouteRule] = []) -> [String] {
        RouteValidator.validate(table, rules: rules).filter { $0.severity == .error }.map(\.message)
    }

    @Test("合法表没有错误")
    func validTable() {
        #expect(errors(sample).isEmpty)
    }

    @Test("校验:from 没有节点产出 = 错误")
    func fromNeedsProducer() {
        var table = sample
        table.routes.append(Route(from: "webhook.github", to: "main"))
        table.nodes["main"]?.consumes.append("webhook.*")
        #expect(errors(table).contains { $0.contains("没有任何节点的 produces 产出「webhook.github」") })
    }

    @Test("校验:to 节点未声明 = 错误;to 的 consumes 不覆盖 from = 错误")
    func toMustExistAndConsume() {
        var table = sample
        table.routes.append(Route(from: "task.desktop", to: "desktip"))
        table.routes.append(Route(from: "input.typed", to: "desktop"))
        let found = errors(table)
        #expect(found.contains { $0.contains("desktip 没有在 nodes 里声明") })
        #expect(found.contains { $0.contains("desktop 的 consumes 没有声明吃「input.typed」") })
    }

    @Test("校验:source 引用未声明节点 = 错误")
    func sourceMustBeDeclared() {
        var table = sample
        table.routes.append(Route(from: "input.typed", to: "main", source: "keybaord"))
        #expect(errors(table).contains { $0.contains("source 节点 keybaord 没有在 nodes 里声明") })
    }

    @Test("校验:写了 source 时,from 须由这个 source 节点产出(别的节点产出不算)")
    func sourceMustProduceFrom() {
        var table = sample
        table.nodes["voice"] = NodeDeclaration(produces: ["input.utterance"])
        table.routes.append(Route(from: "input.typed", to: "main", source: "keyboard"))
        #expect(errors(table).isEmpty)
        table.routes.append(Route(from: "input.typed", to: "main", source: "voice"))  // keyboard 产出,但 voice 不产出
        #expect(errors(table).contains { $0.contains("source 节点 voice 的 produces 不产出「input.typed」") })
    }

    @Test("校验:通配 from 只能投给吃得下整个通配的节点")
    func wildcardCoverage() {
        var table = sample
        table.routes.append(Route(from: "input.*", to: "desktop"))
        #expect(errors(table).contains { $0.contains("desktop 的 consumes") })
    }

    @Test("校验:只有 voice、keyboard 可以产出 input.*(含通配交集)")
    func onlyEntryNodesProduceInput() {
        var table = sample
        table.nodes["voice"] = NodeDeclaration(produces: ["input.utterance"])
        #expect(errors(table).isEmpty)
        table.nodes["main"]?.produces.append("input.typed")
        table.nodes["rogue"] = NodeDeclaration(produces: ["input.*"])
        let found = errors(table)
        #expect(found.contains { $0.contains("节点 main") && $0.contains("input.*") })
        #expect(found.contains { $0.contains("节点 rogue") })
    }

    @Test("校验:类型写法不对 = 错误")
    func invalidPattern() {
        var table = sample
        table.nodes["main"]?.consumes.append("*")
        #expect(errors(table).contains { $0.contains("写法不对的类型「*」") })
    }

    @Test("成环只警告:具体到哪几个节点、经哪几类事件")
    func cycleWarning() {
        let warnings = RouteValidator.validate(sample).filter { $0.severity == .warning }
        #expect(warnings.count == 1)
        let text = warnings.first?.message ?? ""
        #expect(text.contains("desktop、main"))
        #expect(text.contains("task.completed") && text.contains("task.desktop"))
        #expect(text.contains("desktop → main") && text.contains("main → desktop"))
        #expect(!text.contains("keyboard"))
    }

    @Test("自环也提示")
    func selfLoopWarning() {
        let table = RouteTable(nodes: ["relay": NodeDeclaration(consumes: ["chain.*"], produces: ["chain.step"])],
                               routes: [Route(from: "chain.step", to: "relay")])
        let warnings = RouteValidator.validate(table).filter { $0.severity == .warning }
        #expect(warnings.count == 1)
        #expect(warnings.first?.message.contains("relay → relay") == true)
    }

    @Test("app 交来的规则一并执行,结果并入")
    func appRules() {
        let rule: RouteRule = { table in
            table.routes.contains { $0.from == "task.completed" && $0.to == "main" }
                ? [] : [.error("结果要回主 Agent")]
        }
        #expect(errors(sample, rules: [rule]).isEmpty)
        var table = sample
        table.routes.removeAll { $0.from == "task.completed" }
        table.nodes["desktop"]?.produces = []
        #expect(errors(table, rules: [rule]) == ["结果要回主 Agent"])
    }

    // MARK: - 加载器

    private func write(_ table: RouteTable, to url: URL) throws {
        try JSONEncoder().encode(table).write(to: url, options: .atomic)
    }

    @Test("用户表不存在 → 默认表;存在且合法 → 整份替换")
    func loaderDefaultAndUser() throws {
        let url = tempURL("json")
        let loader = RouteTableLoader(defaultTable: sample, userTableURL: url)
        let initial = loader.reload()
        #expect(initial.origin == .builtin && initial.table == sample)
        let user = RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: [])
        try write(user, to: url)
        let replaced = loader.reload()
        #expect(replaced.origin == .user && replaced.table == user && loader.current == user)
    }

    @Test("用户表坏(读不出 / 校验不过)→ 默认表 + 问题说明")
    func loaderBadUserTableFallsBack() throws {
        let url = tempURL("json")
        try Data("{ not json".utf8).write(to: url)
        let loader = RouteTableLoader(defaultTable: sample, userTableURL: url)
        let broken = loader.reload()
        #expect(broken.origin == .previous && broken.table == sample)
        #expect(broken.problems.contains { $0.severity == .error && $0.message.contains("读不出") })

        var invalid = sample
        invalid.routes.append(Route(from: "task.desktop", to: "desktip"))
        try write(invalid, to: url)
        let rejected = loader.reload()
        #expect(rejected.table == sample)
        #expect(rejected.problems.contains { $0.message.contains("desktip") })
        #expect(rejected.origin == .previous)
    }

    @Test("热重载失败保留上一份有效的表(不是退回默认表);删掉用户表回到默认表")
    func reloadKeepsLastValid() throws {
        let url = tempURL("json")
        var good = sample
        good.nodes["voice"] = NodeDeclaration(produces: ["input.utterance"])
        try write(good, to: url)
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: url)
        #expect(loader.reload().table == good)
        try Data("[]".utf8).write(to: url)
        let failed = loader.reload()
        #expect(failed.origin == .previous && failed.table == good && loader.current == good)
        try FileManager.default.removeItem(at: url)
        #expect(loader.reload().table == .empty)
    }

    @Test("app 规则不过:用户表被拒,用默认表")
    func loaderAppliesRules() throws {
        let url = tempURL("json")
        try write(RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: []), to: url)
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: url,
                                      rules: [{ $0.nodes["main"] == nil ? [.error("缺主 Agent")] : [] }])
        let load = loader.reload()
        #expect(load.origin == .previous && load.table == .empty)
        #expect(load.problems.contains { $0.message == "缺主 Agent" })
    }

    @Test("换规则:按新规则重新校验用户表;新规则下不合格就沿用上一份有效的表并报问题,合格的照常采用")
    func replaceRulesRevalidates() throws {
        let url = tempURL("json")
        let user = RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: [])
        try write(user, to: url)
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: url)
        #expect(loader.reload().origin == .user)
        let strict = loader.replaceRules([{ $0.nodes["main"] == nil ? [.error("缺主 Agent")] : [] }])
        #expect(strict.origin == .previous && strict.table == user && loader.current == user)
        #expect(strict.problems.contains { $0.message == "缺主 Agent" })
        let relaxed = loader.replaceRules([])
        #expect(relaxed.origin == .user && relaxed.problems.isEmpty)
        // 换了规则之后的普通重载也按新规则
        _ = loader.replaceRules([{ _ in [.error("一律不过")] }])
        #expect(loader.reload().problems.contains { $0.message == "一律不过" })
        try FileManager.default.removeItem(at: url)
    }

    @Test("目录监视:用户表被新建、替换都会触发重载;无关文件不触发")
    func watcherTriggersReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("routes.json")
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: url)
        loader.reload()
        let seen = LoadSink()
        loader.startWatching { seen.append($0) }
        defer { loader.stopWatching() }

        // 无关文件不触发:先写它、再建用户表,等到用户表那次重载;此前不该有别的重载(目录事件按先后送到)。
        // 两次事件被合并成一次时查不出多余的那次——这是不等墙钟的代价
        try Data("x".utf8).write(to: dir.appendingPathComponent("other.txt"))
        let user = RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: [])
        try write(user, to: url)  // 新建
        await seen.until { $0.last?.table == user }
        #expect(seen.all.allSatisfy { $0.table == user })

        let second = RouteTable(nodes: user.nodes.merging(["voice": NodeDeclaration(produces: ["input.utterance"])]) { a, _ in a },
                                routes: [])
        try write(second, to: url)  // 原子替换
        await seen.until { $0.last?.table == second }
        #expect(loader.current == second)
    }
}

extension RouteTableTests {
    @Test("运行中热重载读到坏表:hub 装的是改坏之前那份用户表,不是默认表、也不是坏表")
    func hotReloadBadTableKeepsPreviousInHub() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("routes.json")
        let good = RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: [])
        try write(good, to: url)
        let loader = RouteTableLoader(defaultTable: sample, userTableURL: url)
        #expect(loader.reload().table == good)
        let hub = EventHub(store: .inMemory(), routes: .empty)  // 起点故意不是 good:看重载后装进去的是哪份
        let seen = LoadSink()
        // 与 startWatching(installingInto:) 同一套装表回调,只是装表的事由测试收着、自己执行(不等它被调度)
        let installs = WorkSink()
        loader.startWatching(onReload: loader.installer(into: hub, schedule: { installs.append($0) }, onReload: { seen.append($0) }))
        defer { loader.stopWatching() }
        try Data("{ 坏了".utf8).write(to: url)
        await seen.until { $0.last?.origin == .previous }
        for install in installs.all { await install() }
        #expect(await hub.routes == good)
    }
}

extension RouteTableTests {
    @Test("装表的事乱序执行:后执行的那件(哪怕是旧回调排的)装的也是最新的表")
    func installOutOfOrderKeepsLatest() async throws {
        let url = tempURL("json")
        let first = RouteTable(nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])], routes: [])
        let second = RouteTable(nodes: ["voice": NodeDeclaration(produces: ["input.utterance"])], routes: [])
        let loader = RouteTableLoader(defaultTable: .empty, userTableURL: url)
        let hub = EventHub(store: .inMemory(), routes: .empty)
        let queued = WorkSink()
        let handle = loader.installer(into: hub, schedule: { queued.append($0) }, onReload: { _ in })
        try write(first, to: url)
        handle(loader.reload())
        try write(second, to: url)
        handle(loader.reload())
        let works = queued.all
        #expect(works.count == 2)
        for work in works.reversed() { await work() }  // 新的先执行,旧回调排的那件后执行
        #expect(await hub.routes == second)
    }
}

private final class WorkSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [@Sendable () async -> Void] = []
    func append(_ work: @escaping @Sendable () async -> Void) { lock.withLock { items.append(work) } }
    var all: [@Sendable () async -> Void] { lock.withLock { items } }
}

private final class LoadSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RouteTableLoad] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func append(_ load: RouteTableLoad) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            items.append(load)
            defer { waiters = [] }
            return waiters
        }
        ready.forEach { $0.resume() }
    }
    var all: [RouteTableLoad] { lock.withLock { items } }

    /// 等到收到的加载满足条件:每来一次重查一次,不看墙钟;实现退化(不再来加载)时到点记一条失败(记在调用处),不再挂住
    func until(_ condition: @escaping ([RouteTableLoad]) -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
    }

    private func unboundedUntil(_ condition: ([RouteTableLoad]) -> Bool) async {
        while !condition(all) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let met = lock.withLock { () -> Bool in
                    if condition(items) { return true }
                    waiters.append(continuation)
                    return false
                }
                if met { continuation.resume() }
            }
        }
    }
}


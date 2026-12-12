import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// 任务协议对路由表的校验(ADR-0024 4.5 第 7 条;第 6 节第 6 步验收里「路由写错了不静默」几条)。
@Suite("TaskRouteRules")
struct TaskRouteRulesTests {
    private let rules = BuiltinRoutes.taskRules

    private func errors(_ table: RouteTable, rules: TaskRouteRules = BuiltinRoutes.taskRules) -> [String] {
        RouteValidator.validate(table, rules: rules.all).filter { $0.severity == .error }.map(\.message)
    }

    /// 默认表去掉若干路由
    private func table(removing removed: [Route] = [], editing edit: (inout RouteTable) -> Void = { _ in }) -> RouteTable {
        var table = BuiltinRoutes.table
        table.routes.removeAll { removed.contains($0) }
        edit(&table)
        return table
    }

    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vela-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("内建默认表通过通用校验与任务规则;成环只是提示")
    func builtinPasses() {
        let problems = RouteValidator.validate(BuiltinRoutes.table, rules: rules.all)
        #expect(problems.filter { $0.severity == .error }.isEmpty, "\(problems)")
        #expect(problems.contains { $0.severity == .warning && $0.message.contains("成环") })
    }

    @Test("默认表的投递:入口到主 Agent,派活到干活 Agent 与看板,结果回主 Agent 与看板")
    func builtinTargets() {
        let table = BuiltinRoutes.table
        #expect(table.targets(forType: "input.utterance", source: "voice") == ["main"])
        #expect(table.targets(forType: "input.typed", source: "keyboard") == ["main"])
        #expect(table.targets(forType: "task.desktop", source: "main") == ["desktop", "board"])
        #expect(table.targets(forType: "task.desktop.notice", source: "main") == ["desktop", "board"])
        #expect(table.targets(forType: "task.desktop.stop", source: "main") == ["desktop", "board"])
        #expect(table.targets(forType: "task.progress", source: "desktop") == ["board"])
        #expect(Set(table.targets(forType: "task.completed", source: "desktop")) == ["board", "main"])
        #expect(Set(table.targets(forType: "task.failed", source: "app")) == ["board", "main"])
        #expect(Set(table.targets(forType: "task.undelivered", source: "desktop")) == ["board", "main"])
    }

    @Test("能派的类型:逐字声明 task.<自己的 id> 的节点;看板吃 task.* 不算,保留后缀不算")
    func dispatchableKinds() {
        #expect(TaskRouteRules.dispatchableKinds(in: BuiltinRoutes.table) == ["desktop", "rewrite"])
        let withResearch = table { table in
            table.nodes["research"] = NodeDeclaration(consumes: TaskRouteRules.taskTypes(of: "research"))
            table.nodes["progress"] = NodeDeclaration(consumes: ["task.progress"])
        }
        #expect(TaskRouteRules.dispatchableKinds(in: withResearch) == ["desktop", "research", "rewrite"])
    }

    @Test("漏掉结果回主 Agent 的路由:报错")
    func missingResultRoute() {
        let problems = errors(table(removing: [Route(from: "task.completed", to: "main")]))
        #expect(problems.contains { $0.contains("task.completed") && $0.contains("回不到主 Agent") })
    }

    @Test("组装根补发的失败只路由到看板、不回主 Agent:报错")
    func restartFailureMustReachMain() {
        let problems = errors(table(removing: [Route(from: "task.failed", to: "main")]) { table in
            for kind in BuiltinRoutes.workerKinds { table.routes.append(Route(from: "task.failed", to: "main", source: kind)) }
        })
        #expect(problems == ["app 发的「task.failed」回不到主 Agent:缺一条 task.failed → main 的路由"])
    }

    @Test("节点名拼错:认不得的节点报错")
    func misspelledNode() {
        let typo = table { table in
            table.nodes["desktip"] = table.nodes.removeValue(forKey: "desktop")
            table.routes = table.routes.map { route in
                route.to == "desktop" ? Route(from: route.from, to: "desktip", source: route.source) : route
            }
        }
        let problems = errors(typo)
        #expect(problems.contains { $0.contains("desktip") && $0.contains("不认得") })
    }

    @Test("干活 Agent 缺捎话或停止的路由:报错")
    func missingWorkerRoutes() {
        let problems = errors(table(removing: [Route(from: "task.desktop.stop", to: "desktop")]))
        #expect(problems.contains { $0.contains("task.desktop.stop") && $0.contains("收不到") })
    }

    @Test("任务事件到不了看板:报错")
    func missingBoardRoute() {
        let problems = errors(table(removing: [Route(from: "task.*", to: "board")]))
        #expect(problems.contains { $0.contains("到不了看板") && $0.contains("task.progress") })
        #expect(problems.contains { $0.contains("到不了看板") && $0.contains("task.desktop") })
    }

    @Test("语音、打字两个入口连节点带路由一起删掉:按 app 的入口清单查,仍判不过")
    func deletedEntries() {
        let problems = errors(table(removing: [Route(from: "input.*", to: "main")]) { table in
            table.nodes["voice"] = nil
            table.nodes["keyboard"] = nil
        })
        #expect(problems.contains { $0.contains("入口 voice") && $0.contains("没有路由") })
        #expect(problems.contains { $0.contains("入口 keyboard") && $0.contains("没有在 nodes 里声明") })
    }

    @Test("配了的定时没有路由:报错(入口清单由 app 交来)")
    func deletedScheduleRoute() {
        let withBrief = TaskRouteRules(workerKinds: Set(BuiltinRoutes.workerKinds),
                                       entries: BuiltinRoutes.entries.merging(["brief": ["schedule.brief"]]) { $1 },
                                       appSource: "app")
        let routed = table { table in
            table.nodes["brief"] = NodeDeclaration(produces: ["schedule.brief"])
            table.routes.append(Route(from: "schedule.brief", to: "main"))
        }
        #expect(errors(routed, rules: withBrief).isEmpty)
        var unrouted = routed
        unrouted.routes.removeAll { $0.from == "schedule.brief" }
        #expect(errors(unrouted, rules: withBrief).contains { $0.contains("入口 brief") && $0.contains("没有路由") })
    }

    @Test("主 Agent 固定接收的类型缺了:报错")
    func mainConsumesFixed() {
        let problems = errors(table { table in
            table.nodes["main"]?.consumes.removeAll { $0 == "webhook.*" }
        })
        #expect(problems == ["主 Agent(main)的 consumes 要逐字写上「webhook.*」"])
    }

    @Test("干活 Agent 的类型占用保留后缀:报错")
    func reservedKind() {
        let bad = TaskRouteRules(workerKinds: Set(BuiltinRoutes.workerKinds).union(["stop"]), entries: BuiltinRoutes.entries, appSource: "app")
        #expect(errors(BuiltinRoutes.table, rules: bad).contains { $0.contains("不能叫 stop") })
    }

    @Test("启动时用户表不合格:换成默认表并提示缺了哪条")
    func startupFallsBackToBuiltin() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("routes.json")
        let broken = table(removing: [Route(from: "task.failed", to: "main")])
        try JSONEncoder().encode(broken).write(to: url)
        let loader = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: url, rules: rules.all)
        let load = loader.reload()
        #expect(load.origin == .previous)
        #expect(load.table == BuiltinRoutes.table)
        #expect(load.problems.contains { $0.severity == .error && $0.message.contains("task.failed") })
        #expect(loader.current == BuiltinRoutes.table)
    }

    @Test("启动时用户表合格:整份采用")
    func startupAcceptsValidUserTable() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("routes.json")
        try JSONEncoder().encode(BuiltinRoutes.table).write(to: url)
        let load = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: url, rules: rules.all).reload()
        #expect(load.origin == .user)
        #expect(!load.problems.contains { $0.severity == .error })
    }
}

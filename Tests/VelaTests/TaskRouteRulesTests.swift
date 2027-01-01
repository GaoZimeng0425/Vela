import Foundation
import Testing
import TestTempRoot
@testable import EventCore
@testable import Vela

/// 任务协议对路由表的校验(ADR-0024 4.5 第 7 条;第 6 节第 6 步验收里「路由写错了不静默」几条)。
@Suite("TaskRouteRules", .timeLimit(.minutes(5)))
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
        let url = TestTempRoot.url.appendingPathComponent("vela-routes-\(UUID().uuidString)")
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
        // 结果三类干活 Agent 节点也收得到,按收件的任务认领(ADR-0044)
        let readers = Set(["board", "main"] + BuiltinRoutes.workerKinds)
        #expect(Set(table.targets(forType: "task.completed", source: "desktop")) == readers)
        #expect(Set(table.targets(forType: "task.failed", source: "app")) == readers)
        #expect(Set(table.targets(forType: "task.undelivered", source: "desktop")) == readers)
    }

    @Test("能派的类型:app 认得的干活 Agent 里逐字声明 task.<自己的 id> 的;看板吃 task.* 不算,保留后缀不算")
    func dispatchableKinds() {
        #expect(rules.dispatchableKinds(in: BuiltinRoutes.table) == ["claude-code", "desktop", "opencode", "rewrite"])
        let withResearch = table { table in
            table.nodes["research"] = NodeDeclaration(consumes: TaskRouteRules.taskTypes(of: "research"))
            table.nodes["progress"] = NodeDeclaration(consumes: ["task.progress"])
        }
        let researchRules = TaskRouteRules(workerKinds: Set(BuiltinRoutes.workerKinds).union(["research"]),
                                           entries: BuiltinRoutes.entries, appSource: "app")
        #expect(researchRules.dispatchableKinds(in: withResearch) == (BuiltinRoutes.workerKinds + ["research"]).sorted())
        // app 不认得的 research 不算活
        #expect(rules.dispatchableKinds(in: withResearch) == BuiltinRoutes.workerKinds)
    }

    @Test("看板、主 Agent 逐字写了 task.board / task.main:不当成活")
    func boardAndMainAreNotKinds() {
        let claimed = table { table in
            table.nodes["board"]?.consumes.append("task.board")
            table.nodes["main"]?.consumes.append("task.main")
        }
        #expect(rules.dispatchableKinds(in: claimed) == BuiltinRoutes.workerKinds)
    }

    @Test("干活 Agent 的 produces 去掉进度与失败:报错(hub 会拒收)")
    func workerProducesMissing() {
        let problems = errors(table { table in
            table.nodes["desktop"]?.produces = ["task.completed", "task.undelivered"]
        })
        #expect(problems.contains { $0.contains("desktop 的 produces") && $0.contains("「task.progress」") })
        #expect(problems.contains { $0.contains("desktop 的 produces") && $0.contains("「task.failed」") })
    }

    @Test("组装根的 produces 写错:报错")
    func appProducesWrong() {
        let problems = errors(table { table in
            table.nodes["app"] = NodeDeclaration(produces: ["task.fail"])
        })
        #expect(problems == ["app 的 produces 没有声明「task.failed」:hub 会拒收它发的这类事件(只记一笔日志)"])
    }

    @Test("主 Agent 的 produces 去掉 task.desktop.stop:报错")
    func mainProducesMissingStop() {
        let problems = errors(table { table in
            table.nodes["main"]?.produces.removeAll { $0 == "task.desktop.stop" }
        })
        #expect(problems.contains("main 的 produces 没有声明「task.desktop.stop」:hub 会拒收它发的这类事件(只记一笔日志)"))
    }

    @Test("produces 用通配声明也认(与 hub 同一套判定)")
    func producesWildcardAccepted() {
        let wild = table { table in
            table.nodes["main"]?.produces = ["task.*", "action.*", "scheduling.*"]
            for kind in BuiltinRoutes.workerKinds { table.nodes[kind]?.produces = ["task.*", "action.*"] }
        }
        #expect(errors(wild).isEmpty)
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
        unrouted.routes.removeAll { $0.from == "schedule.brief" || $0.from == "schedule.*" }
        #expect(errors(unrouted, rules: withBrief).contains { $0.contains("入口 brief") && $0.contains("没有路由") })
    }

    @Test("默认表:webhook、定时先问主 Agent;配了任意入口项都能过")
    func builtinTriggerRoutes() {
        let table = BuiltinRoutes.table
        #expect(table.targets(forType: "webhook.github", source: "webhook") == ["main"])
        #expect(table.targets(forType: "schedule.brief", source: "schedule") == ["main"])
        let configured = BuiltinRoutes.routeRules(for: triggers(webhooks: ["github"], schedules: ["brief", "inbox"]))
        #expect(errors(table, rules: configured).isEmpty, "\(errors(table, rules: configured))")
    }

    @Test("配了的 webhook 在用户表里没有入口节点或没有去处:报错")
    func configuredWebhookWithoutRoute() {
        let rules = BuiltinRoutes.routeRules(for: triggers(webhooks: ["github"]))
        let noNode = table(removing: [Route(from: "webhook.*", to: "main")]) { $0.nodes["webhook"] = nil }
        #expect(errors(noNode, rules: rules).contains { $0.contains("入口 webhook") && $0.contains("webhook.github") && $0.contains("没有在 nodes 里声明") })
        #expect(errors(noNode, rules: rules).contains { $0.contains("入口 webhook") && $0.contains("没有路由") })
        // 没配 webhook 时同一张表不报这两条(入口清单按配置来)
        #expect(!errors(noNode).contains { $0.contains("入口 webhook") })
    }

    @Test("直通:干活 Agent 声明吃 schedule.brief、产出 task.<自己>;漏声明产出就报错")
    func directRouteToWorker() {
        let rules = BuiltinRoutes.routeRules(for: triggers(schedules: ["brief"]))
        let direct = table { table in
            table.routes.append(Route(from: "schedule.brief", to: "desktop", source: "schedule"))
            table.nodes["desktop"]?.consumes.append("schedule.brief")
            table.nodes["desktop"]?.produces.append("task.desktop")
        }
        #expect(errors(direct, rules: rules).isEmpty, "\(errors(direct, rules: rules))")
        var undeclared = direct
        undeclared.nodes["desktop"]?.produces.removeAll { $0 == "task.desktop" }
        #expect(errors(undeclared, rules: rules) == [
            "干活 Agent desktop 有 webhook / 定时直通给它,但 produces 没有声明「task.desktop」:它包出来的任务事件会被 hub 拒收",
        ])
        // 通配路由 schedule.* 直通也算
        var wildcard = direct
        wildcard.routes.removeAll { $0.from == "schedule.brief" && $0.to == "desktop" }
        wildcard.routes.append(Route(from: "schedule.*", to: "desktop"))
        wildcard.nodes["desktop"]?.consumes.append("schedule.*")
        wildcard.nodes["desktop"]?.produces.removeAll { $0 == "task.desktop" }
        #expect(errors(wildcard, rules: rules).contains { $0.contains("desktop") && $0.contains("produces 没有声明") })
    }

    @Test("直通反例:交回的 task.<kind> 只认主 Agent 发的、回不到自己;没逐字吃 task.<kind>")
    func directRouteGaps() {
        let rules = BuiltinRoutes.routeRules(for: triggers(schedules: ["brief"]))
        let direct = table { table in
            table.routes.append(Route(from: "schedule.brief", to: "desktop", source: "schedule"))
            table.nodes["desktop"]?.consumes.append("schedule.brief")
            table.nodes["desktop"]?.produces.append("task.desktop")
        }
        // 1. 接活路由只认主 Agent 发的:自己包出来的任务回不到自己
        var mainOnly = direct
        mainOnly.routes.removeAll { $0 == Route(from: "task.desktop", to: "desktop") }
        mainOnly.routes.append(Route(from: "task.desktop", to: "desktop", source: "main"))
        #expect(errors(mainOnly, rules: rules) == [
            "干活 Agent desktop 有 webhook / 定时直通给它,但它交回的「task.desktop」回不到它自己:缺一条 task.desktop → desktop 的路由",
        ])
        // 2. consumes 用 task.desktop.* 之类而没逐字写 task.desktop(不在可派类型里,接活路由也不合法)
        var noConsume = direct
        noConsume.nodes["desktop"]?.consumes.removeAll { $0 == "task.desktop" }
        #expect(errors(noConsume, rules: rules).contains(
            "干活 Agent desktop 有 webhook / 定时直通给它,但 consumes 没有逐字写「task.desktop」:它包出来的任务没人接"))
        // 3. 看板只收主 Agent 派的活:直通包出来的建不了卡
        var boardMainOnly = direct
        boardMainOnly.routes.removeAll { $0 == Route(from: "task.*", to: "board") }
        boardMainOnly.routes += [Route(from: "task.*", to: "board", source: "main"), Route(from: "task.*", to: "board", source: "app")]
        boardMainOnly.routes += BuiltinRoutes.workerKinds.map { Route(from: "task.progress", to: "board", source: $0) }
        boardMainOnly.routes += BuiltinRoutes.workerKinds.flatMap { kind in
            TaskRouteRules.resultTypes.map { Route(from: $0, to: "board", source: kind) }
        }
        #expect(errors(boardMainOnly, rules: rules) == [
            "干活 Agent desktop 有 webhook / 定时直通给它,但它交回的「task.desktop」到不了看板:缺一条 task.* → board 的路由",
        ])
    }

    @Test("新入口配置接不住:按当前路由表逐项指出缺什么;默认表全都接得住")
    func routeGaps() {
        let config = triggers(webhooks: ["github"], schedules: ["brief"])
        #expect(config.routeGaps(in: BuiltinRoutes.table, tableName: "routes.json").isEmpty)
        let noSchedule = table(removing: [Route(from: "schedule.*", to: "main")]) { $0.nodes["webhook"] = nil }
        #expect(config.routeGaps(in: noSchedule, tableName: "routes.json") == [
            "新入口 schedule.brief 在你的 routes.json 里没有去处,先给它加路由",
            "新入口 webhook.github 在你的 routes.json 里没有入口节点:先在 nodes 里给 webhook 声明产出它",
        ])
    }

    @Test("入口配置变了:加载器换规则后按新的入口清单重新校验")
    func replaceRulesWithTriggers() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("routes.json")
        let withoutSchedule = table(removing: [Route(from: "schedule.*", to: "main")])
        try JSONEncoder().encode(withoutSchedule).write(to: url)
        let loader = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: url, rules: rules.all)
        #expect(loader.reload().origin == .user)
        let load = loader.replaceRules(BuiltinRoutes.routeRules(for: triggers(schedules: ["brief"])).all)
        #expect(load.origin == .previous)
        #expect(load.problems.contains { $0.message.contains("schedule.brief") && $0.message.contains("没有路由") })
    }

    private func triggers(webhooks: [String] = [], schedules: [String] = []) -> TriggerConfig {
        var config = TriggerConfig()
        config.webhooks = webhooks.map { WebhookTrigger(name: $0, title: nil, instruction: "看看", secret: String(repeating: "s", count: 16)) }
        config.schedules = schedules.map { ScheduleTrigger(name: $0, title: nil, instruction: "做", spec: .every(minutes: 30)) }
        return config
    }

    @Test("主 Agent 固定接收的类型缺了:报错")
    func mainConsumesFixed() {
        let problems = errors(table { table in
            table.nodes["main"]?.consumes.removeAll { $0 == "webhook.*" }
        })
        // 默认表的 webhook.* → main 也随之吃不下(通用校验),两条都报
        #expect(problems.contains("主 Agent(main)的 consumes 要逐字写上「webhook.*」"))
        #expect(problems.allSatisfy { $0.contains("webhook.*") })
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

    @Test("合格的用户表:按来源过滤的结果路由、通配入口路由、分开写的看板路由都能过")
    func validUserTables() {
        // 1. 结果按发出方逐条写(带 source),不用一条通配
        let bySource = table(removing: BuiltinRoutes.table.routes.filter { $0.from.hasPrefix("task.") && $0.to == "main" }) { table in
            for sender in BuiltinRoutes.workerKinds {
                table.routes += TaskRouteRules.resultTypes.map { Route(from: $0, to: "main", source: sender) }
            }
            table.routes.append(Route(from: "task.failed", to: "main", source: "app"))
        }
        #expect(errors(bySource).isEmpty, "\(errors(bySource))")
        // 2. 入口逐类写、主 Agent 的产出用通配
        let perEntry = table(removing: [Route(from: "input.*", to: "main")]) { table in
            table.routes += [Route(from: "input.utterance", to: "main", source: "voice"),
                             Route(from: "input.typed", to: "main", source: "keyboard")]
            table.nodes["main"]?.produces = ["task.*", "scheduling.*"]
        }
        #expect(errors(perEntry).isEmpty, "\(errors(perEntry))")
        // 3. 看板不用 task.* 一条,按类分开写
        let splitBoard = table(removing: [Route(from: "task.*", to: "board")]) { table in
            table.routes += (BuiltinRoutes.workerKinds.flatMap { ["task.\($0).*", "task.\($0)"] }
                + ["task.progress", "task.completed", "task.failed", "task.undelivered"])
                .map { Route(from: $0, to: "board") }
        }
        #expect(errors(splitBoard).isEmpty, "\(errors(splitBoard))")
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

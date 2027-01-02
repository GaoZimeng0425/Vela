import EventCore
import Foundation
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 干活 Agent 增减时 routes.json 跟着改(ADR-0064 决定 9)
@Suite("RouteSync", .timeLimit(.minutes(5)))
struct RouteSyncTests {
    private let home = TestTempRoot.url.appendingPathComponent("vela-route-sync-\(UUID().uuidString)")
    private var routes: URL { home.appendingPathComponent("routes.json") }
    private let builtin = AgentProfile.builtinWorkers.map(\.id)
    private var routeSync: RouteSync { RouteSync(home: home) }

    init() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("agents"), withIntermediateDirectories: true)
        try JSONEncoder().encode(BuiltinRoutes.defaultTable()).write(to: routes)
    }

    private func read() throws -> RouteTable { try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: routes)) }

    private func errors(_ table: RouteTable, kinds: [String], dormant: Set<String> = []) -> [EventCoreProblem] {
        let rules = BuiltinRoutes.routeRules(for: .empty, workers: kinds, dormant: dormant)
        return RouteValidator.validate(table, rules: rules.all).filter { $0.severity == .error }
    }

    @Test("新的 agent:派得到、结果回得来、插件结果收得到,别的 agent 能派给它;原有的路由不动")
    func adds() throws {
        let before = try read()
        let kinds = builtin + ["notes"]
        routeSync.run(kinds: kinds)
        let table = try read()
        #expect(errors(table, kinds: kinds).isEmpty)
        #expect(BuiltinRoutes.routeRules(for: .empty, workers: kinds).dispatchableKinds(in: table).contains("notes"))
        for type in ["task.completed", "outcome.failed.slack.reply"] {
            #expect(table.targets(forType: type, source: "plugin").contains("notes"))
        }
        for sender in ["main", "desktop", "notes"] {
            #expect(table.declares(node: sender, produces: "task.notes") == true)
        }
        #expect(Array(table.routes.prefix(before.routes.count)) == before.routes)
    }

    @Test("删掉的 agent:节点、路由与别处的声明都摘掉,表照样过得了校验,回到原样")
    func removes() throws {
        let before = try read()
        routeSync.run(kinds: builtin + ["notes"])
        routeSync.run(kinds: builtin)
        let table = try read()
        #expect(errors(table, kinds: builtin).isEmpty)
        #expect(table == before)
    }

    @Test("处理过的不再补:用户从表里删掉它的路由,下次不写回来")
    func respectsRemoval() throws {
        let kinds = builtin + ["notes"]
        routeSync.run(kinds: kinds)
        let trimmed = RouteEdits.removing(["notes"], from: try read())
        try JSONEncoder().encode(trimmed).write(to: routes)
        routeSync.run(kinds: kinds)
        #expect(try read() == trimmed)
    }

    @Test("文件写错了的 agent:路由留着,整张表照常采用,只是派不到")
    func brokenAgentFile() throws {
        routeSync.run(kinds: builtin + ["notes"])
        let table = try read()
        try Data("{".utf8).write(to: home.appendingPathComponent("agents/notes.json"))
        routeSync.run(kinds: builtin)
        #expect(try read() == table)
        #expect(routeSync.dormant(builtin) == ["notes"])
        #expect(errors(table, kinds: builtin, dormant: ["notes"]).isEmpty)
    }

    @Test("agents 目录列不出来:一条路由也不摘")
    func unlistableDirectory() throws {
        routeSync.run(kinds: builtin + ["notes"])
        let table = try read()
        let agents = home.appendingPathComponent("agents")
        try FileManager.default.removeItem(at: agents)
        try Data().write(to: agents)
        routeSync.run(kinds: AgentProfileStore.load(from: agents).profiles.map(\.id))
        #expect(try read() == table)
    }

    @Test("设置页:补齐缺的、清掉不认得的")
    func settingsButtons() throws {
        let rules = BuiltinRoutes.routeRules(for: .empty, workers: builtin)
        let factory = BuiltinRoutes.defaultTable(workers: builtin.sorted())
        #expect(RouteEdits.filled(nil, rules: rules) == factory)
        let bare = RouteEdits.filled(BuiltinRoutes.taskTable(workers: ["desktop"]), rules: rules)
        #expect(errors(bare, kinds: builtin).isEmpty)
        #expect(bare.targets(forType: "task.opencode", source: "main").contains("opencode"))
        let stale = RouteEdits.adding(["gone"], to: factory)
        #expect(!errors(stale, kinds: builtin).isEmpty)
        #expect(RouteEdits.cleaned(stale, rules: rules) == factory)
    }
}

import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// 入口配置与路由表在同一条队列上重载(8a 评审定的接线约定)
@Suite("TriggerRouteReloader", .timeLimit(.minutes(1)))
struct TriggerRouteReloaderTests {
    private let brief = #"{"schedules": [{"name": "brief", "instruction": "整理日程", "at": "09:00"}]}"#

    private func setUp() throws -> (dir: URL, reloader: TriggerRouteReloader) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let triggers = TriggerConfigLoader(url: dir.appendingPathComponent("triggers.json"))
        return (dir, TriggerRouteReloader(routes: routes, triggers: triggers))
    }

    private func writeRoutes(_ table: RouteTable, in dir: URL) throws {
        try JSONEncoder().encode(table).write(to: dir.appendingPathComponent("routes.json"), options: .atomic)
    }

    private func writeTriggers(_ text: String, in dir: URL) throws {
        let url = dir.appendingPathComponent("triggers.json")
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private var withoutSchedule: RouteTable {
        var table = BuiltinRoutes.table
        table.routes.removeAll { $0.from == "schedule.*" }
        return table
    }

    @Test("路由表接不住:入口配置整体不采用并留提示;路由表补上后再读一次,采用并清掉提示,规则换成新入口清单")
    func refusedThenAdmittedAfterRoutesChange() throws {
        let (dir, reloader) = try setUp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeRoutes(withoutSchedule, in: dir)
        try writeTriggers(brief, in: dir)
        let start = reloader.reloadRoutes()
        #expect(start.routes?.origin == .user)
        #expect(start.triggers?.origin == .previous && reloader.triggers.current == .empty)
        #expect(reloader.unroutedProblems == ["新入口 schedule.brief 在你的 routes.json 里没有去处,先给它加路由"])

        try writeRoutes(BuiltinRoutes.table, in: dir)
        let fixed = reloader.reloadRoutes()
        #expect(fixed.triggers?.origin == .file && reloader.triggers.current.schedules.map(\.name) == ["brief"])
        #expect(fixed.routes?.origin == .user && reloader.routes.current == BuiltinRoutes.table)
        #expect(reloader.unroutedProblems.isEmpty)
        // 规则已按新入口清单:再把去处删掉的路由表不采用
        try writeRoutes(withoutSchedule, in: dir)
        let broken = reloader.reloadRoutes()
        #expect(broken.routes?.origin == .previous && broken.triggers == nil)
        #expect(broken.routes?.problems.contains { $0.message.contains("schedule.brief") } == true)
    }

    @Test("入口配置改坏了:不是「接不住」,旧的接不住提示清掉;入口配置没变不换规则")
    func staleUnroutedCleared() throws {
        let (dir, reloader) = try setUp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeRoutes(withoutSchedule, in: dir)
        try writeTriggers(brief, in: dir)
        reloader.reloadRoutes()
        #expect(!reloader.unroutedProblems.isEmpty)
        try writeTriggers("{ nope", in: dir)
        let broken = reloader.reloadTriggers()
        #expect(broken.triggers?.origin == .previous && broken.routes == nil)
        #expect(reloader.unroutedProblems.isEmpty)
    }

    @Test("默认表接得住任意入口:读入口配置即采用,并按新清单换规则")
    func builtinAdmitsAll() throws {
        let (dir, reloader) = try setUp()
        defer { try? FileManager.default.removeItem(at: dir) }
        reloader.reloadRoutes()
        try writeTriggers(brief, in: dir)
        let load = reloader.reloadTriggers()
        #expect(load.triggers?.origin == .file && load.routes?.origin == .builtin)
        #expect(reloader.unroutedProblems.isEmpty)
    }

    @Test("监视器的动静按指纹判断:两份文件都没变(同目录别的文件写了)不重读;改了权限算变了;路由表变了顺带重读入口配置")
    func reloadIfChanged() throws {
        let (dir, reloader) = try setUp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeTriggers(brief, in: dir)
        reloader.reloadRoutes()
        try Data("x".utf8).write(to: dir.appendingPathComponent("events.sqlite-wal"))
        #expect(reloader.reloadIfChanged() == nil)
        let url = dir.appendingPathComponent("triggers.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let loosened = try #require(reloader.reloadIfChanged())
        #expect(loosened.routes == nil && loosened.triggers?.origin == .previous)
        #expect(reloader.reloadIfChanged() == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(reloader.reloadIfChanged()?.triggers?.origin == .file)
        try writeRoutes(BuiltinRoutes.table, in: dir)
        let both = try #require(reloader.reloadIfChanged())
        #expect(both.routes?.origin == .user && both.triggers?.origin == .file)
    }
}

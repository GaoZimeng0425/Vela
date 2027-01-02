import EventCore
import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 初始化时写 routes.json(ADR-0064 决定 2、3):运行时不再补,补的那几类要在这里一次写进文件
@Suite("初始化:routes.json", .timeLimit(.minutes(5)))
struct RouteSeedTests {
    private let home = TestTempRoot.url.appendingPathComponent("vela-route-seed-\(UUID().uuidString)")
    private var routes: URL { home.appendingPathComponent("routes.json") }
    private var marker: URL { home.appendingPathComponent(HomeSeed.versionFile) }
    private var help: URL { home.appendingPathComponent("skills/vela-help.md") }

    private func read() throws -> RouteTable { try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: routes)) }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// 0.x 版用户抄的默认表:只有主 Agent、desktop、rewrite 那几行
    private var old: RouteTable { BuiltinRoutes.taskTable(workers: ["desktop", "rewrite"]) }

    /// 这一版之前运行时的补法
    private func runtimeCompleted(_ table: RouteTable) -> RouteTable {
        let agents = PluginRoutes.completing(ExternalAgentRoutes.completing(table))
        return DreamRoutes.completing(ScheduleRoutes.completing(agents))
    }

    @Test("升级:已有的表按原来的顺序补上四类,生效的表与原来一模一样;改写前的原样留一份备份")
    func migrates() throws {
        let original = try JSONEncoder().encode(old)
        try write(original, to: routes)
        try write(Data("1".utf8), to: marker)
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(try read() == runtimeCompleted(old))
        #expect(try Data(contentsOf: home.appendingPathComponent("routes.json.before-seed")) == original)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "\(HomeSeed.version)")
    }

    @Test("没有 routes.json:按现在的身份清单(含自定义的)写出完整的一份")
    func generates() throws {
        try write(Data(#"{"summary": "记笔记", "systemPrompt": "你来记。"}"#.utf8), to: home.appendingPathComponent("agents/notes.json"))
        #expect(HomeSeed.run(home: home) == .seeded)
        let kinds = AgentProfileStore.load(from: home.appendingPathComponent("agents")).profiles.map(\.id)
        #expect(kinds.contains("notes"))
        #expect(try read() == BuiltinRoutes.defaultTable(workers: kinds))
    }

    @Test("读不出或校验不过:文件逐字不动,版本不记,别的步骤记下了、删掉的不补回")
    func leavesBrokenFile() throws {
        for broken in ["{ 坏了", #"{"nodes": {}, "routes": []}"#] {
            try? FileManager.default.removeItem(at: home)
            try write(Data(broken.utf8), to: routes)
            guard case .failed = HomeSeed.run(home: home) else {
                Issue.record("应当报失败")
                return
            }
            #expect(try String(contentsOf: routes, encoding: .utf8) == broken)
            #expect(try String(contentsOf: marker, encoding: .utf8) != "\(HomeSeed.version)")
            try FileManager.default.removeItem(at: help)
            try write(try JSONEncoder().encode(old), to: routes)
            #expect(HomeSeed.run(home: home) == .seeded)
            #expect(!FileManager.default.fileExists(atPath: help.path), "上次写成了的步骤不重来")
            #expect(try read() == runtimeCompleted(old))
        }
    }

    @Test("记下版本后删掉的 routes.json 不补回")
    func deletionSticks() throws {
        HomeSeed.run(home: home)
        try FileManager.default.removeItem(at: routes)
        #expect(HomeSeed.run(home: home, version: HomeSeed.version + 1) == .seeded)
        #expect(!FileManager.default.fileExists(atPath: routes.path))
    }
}

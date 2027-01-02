import EventCore
import Foundation
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 身份文件是唯一来源(ADR-0064 决定 7、8):初始化写出 desktop,旧文件迁移成完整定义
@Suite("初始化:身份文件", .timeLimit(.minutes(5)))
struct IdentitySeedTests {
    private let home = TestTempRoot.url.appendingPathComponent("vela-identity-seed-\(UUID().uuidString)")
    private var routes: URL { home.appendingPathComponent("routes.json") }
    private func agent(_ id: String) -> URL { home.appendingPathComponent("agents/\(id).json") }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// 上一版装过的样子:版本 2,表里有 desktop 与 rewrite
    private func installVersion2() throws {
        try write("2", to: home.appendingPathComponent(HomeSeed.versionFile))
        let table = BuiltinRoutes.defaultTable(workers: ["claude-code", "desktop", "opencode", "rewrite"])
        try write(String(decoding: try JSONEncoder().encode(table), as: UTF8.self), to: routes)
    }

    private func loaded() -> AgentProfileStore.Loaded { AgentProfileStore.load(from: home.appendingPathComponent("agents")) }
    private func table() throws -> RouteTable { try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: routes)) }

    /// 表与读到的身份对得上(对不上就整张停用)
    private func routeErrors() throws -> [EventCoreProblem] {
        let rules = BuiltinRoutes.routeRules(for: .empty, workers: loaded().profiles.map(\.id))
        return RouteValidator.validate(try table(), rules: rules.all).filter { $0.severity == .error }
    }

    @Test("新装:写出完整的 desktop,没有 rewrite;删掉 desktop 不补回,它的路由跟着摘掉")
    func freshInstall() throws {
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(loaded().profiles.first { $0.id == "desktop" } == AgentProfile.desktop)
        #expect(!FileManager.default.fileExists(atPath: agent("rewrite").path))
        #expect(try routeErrors().isEmpty)

        try FileManager.default.removeItem(at: agent("desktop"))
        #expect(HomeSeed.run(home: home, version: HomeSeed.version + 1) == .seeded)
        #expect(!FileManager.default.fileExists(atPath: agent("desktop").path))
        RouteSync(home: home).run(kinds: loaded().profiles.map(\.id))
        #expect(try table().nodes["desktop"] == nil)
        #expect(try routeErrors().isEmpty)
    }

    @Test("旧的只写部分字段的文件填成完整定义:写过的原样,权限不变,原文件留备份;rewrite 成了用户自己的身份")
    func fillsPartialFiles() throws {
        try installVersion2()
        let original = #"{"skills": ["keep-case"]}"#
        try write(original, to: agent("rewrite"))
        try write(#"{"systemPrompt": "我改过的", "maxConcurrent": 3}"#, to: agent("desktop"))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: agent("rewrite").path)
        #expect(HomeSeed.run(home: home) == .seeded)

        let profiles = loaded().profiles
        let rewrite = AgentProfile.retiredRewrite
        #expect(profiles.first { $0.id == "rewrite" } == AgentProfile(
            id: "rewrite", summary: rewrite.summary, systemPrompt: rewrite.systemPrompt, toolNames: rewrite.toolNames,
            observesScreen: false, skillNames: ["keep-case"]))
        let desktop = profiles.first { $0.id == "desktop" }
        #expect(desktop?.systemPrompt == "我改过的" && desktop?.maxConcurrent == 3 && desktop?.summary == AgentProfile.desktop.summary)
        let mode = try FileManager.default.attributesOfItem(atPath: agent("rewrite").path)[.posixPermissions] as? Int
        #expect(mode == 0o640)
        let backup = home.appendingPathComponent("agents-before-seed/rewrite.json")
        #expect(try String(contentsOf: backup, encoding: .utf8) == original)
        #expect(try routeErrors().isEmpty)
        #expect(try table().nodes["rewrite"] != nil)
    }

    @Test("有 rewrite 路由但没有 rewrite.json:摘掉节点,表不停用;desktop 照样写出来")
    func dropsRewriteNode() throws {
        try installVersion2()
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(try table().nodes["rewrite"] == nil)
        #expect(loaded().profiles.contains { $0.id == "desktop" })
        #expect(try routeErrors().isEmpty)
    }

    @Test("写错的文件不动;改好以后的启动再填")
    func keepsBrokenFile() throws {
        try installVersion2()
        try write("{ 坏了", to: agent("desktop"))
        guard case .failed = HomeSeed.run(home: home) else {
            Issue.record("应当报失败")
            return
        }
        #expect(try String(contentsOf: agent("desktop"), encoding: .utf8) == "{ 坏了")
        try write(#"{"mcp": ["pulse"]}"#, to: agent("desktop"))
        #expect(HomeSeed.run(home: home) == .seeded)
        #expect(loaded().profiles.first { $0.id == "desktop" }?.mcpServers == ["pulse"])
    }
}

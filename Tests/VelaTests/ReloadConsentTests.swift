import AgentCore
import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// MCP 换了定义之后,「始终允许」里记的它的工具要清掉:设置页保存、手改后开工现读、退出后改再启动三条路
@MainActor
@Suite("MCP 定义变了撤同意", .timeLimit(.minutes(1)))
struct ReloadConsentTests {
    private let rules: Set<String> = ["mcp-tool:a/x", "mcp-tool:b/y", "mcp-tool:plugin_box/rename_file", "script"]

    private final class Rig {
        let directory = TestTempRoot.url.appendingPathComponent("consent-\(UUID().uuidString)")
        var url: URL { directory.appendingPathComponent("mcp.json") }

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func write(a: String) throws {
            let json = #"{"servers":[{"name":"a","command":"/bin/\#(a)","env":{"T":"tok-123"}},{"name":"b","command":"/bin/cat"}]}"#
            try Data(json.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        func mounting(_ permissions: PermissionState) -> MCPMounting {
            let mounting = MCPMounting(configURL: url) { _ in }
            mounting.guardConsent(permissions)
            return mounting
        }
    }

    /// 记过指纹、清单里有东西的一次运行
    private func started(_ rig: Rig) throws -> (MCPMounting, PermissionState) {
        try rig.write(a: "cat")
        let permissions = PermissionState()
        let mounting = rig.mounting(permissions)
        permissions.replaceAlwaysRules(rules)
        return (mounting, permissions)
    }

    @Test("手改 mcp.json、没 /reload:下一件任务开工现读时撤")
    func editedThenLoaded() throws {
        let rig = try Rig()
        let (mounting, permissions) = try started(rig)
        _ = mounting.loadConfig()
        #expect(permissions.alwaysRules == rules)
        try rig.write(a: "echo")
        _ = mounting.loadConfig()
        #expect(permissions.alwaysRules == rules.subtracting(["mcp-tool:a/x"]))
    }

    @Test("/reload(设置页保存走的也是它):撤")
    func reloaded() async throws {
        let rig = try Rig()
        let (mounting, permissions) = try started(rig)
        try rig.write(a: "echo")
        _ = await mounting.reload()
        #expect(permissions.alwaysRules == rules.subtracting(["mcp-tool:a/x"]))
    }

    @Test("退出后改、再启动:存盘的指纹认得出;指纹里没有原文")
    func editedWhileQuit() throws {
        let rig = try Rig()
        let (_, first) = try started(rig)
        #expect(!first.definitions.values.joined().contains("tok-123"))
        let same = PermissionState(alwaysRules: first.alwaysRules, definitions: first.definitions)
        _ = rig.mounting(same)
        #expect(same.alwaysRules == rules)
        try rig.write(a: "echo")
        let second = PermissionState(alwaysRules: first.alwaysRules, definitions: first.definitions)
        _ = rig.mounting(second)
        #expect(second.alwaysRules == rules.subtracting(["mcp-tool:a/x"]))
    }

    @Test("启动时 mcp.json 读不出:不拿空清单去撤")
    func brokenFileAtLaunch() throws {
        let rig = try Rig()
        let (_, first) = try started(rig)
        try Data("{".utf8).write(to: rig.url)
        let second = PermissionState(alwaysRules: first.alwaysRules, definitions: first.definitions)
        _ = rig.mounting(second)
        #expect(second.alwaysRules == rules)
    }
}

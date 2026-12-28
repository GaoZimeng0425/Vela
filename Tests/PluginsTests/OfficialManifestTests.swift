import Foundation
import Testing
@testable import Plugins

/// 四个官方清单的原文(见 Fixtures/SOURCES.md),加上同一提交里的几个 skill 与命令文件名
private func official(_ folder: String, listing: [String]) throws -> Result<PluginManifest, PluginManifestError> {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent() // feat-test 读:Tests/PluginsTests/Fixtures/
    let root = tests.appendingPathComponent("Fixtures/\(folder)")
    var files = Dictionary(uniqueKeysWithValues: listing.map { ($0, "") })
    for path in [manifestPath, ".mcp.json"] {
        files[path] = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    return FakeFolder(files: files).parse(folder)
}

/// 官方那几个带的是 MCP 与 skill,没有 services:都归「Agent 配置」,不当插件装
struct OfficialManifestTests {
    @Test(arguments: [
        ("slack", ["skills/slack-api/SKILL.md", "commands/standup.md"], "MCP 和 skill"),
        ("atlassian", ["skills/triage-issue/SKILL.md", "skills/README.md"], "MCP 和 skill"),
        ("github", [], "MCP"),
        ("telegram", ["skills/access/SKILL.md", "server.ts"], "MCP 和 skill"),
    ])
    func belongsToAgentConfig(folder: String, listing: [String], carried: String) throws {
        #expect(try message(official(folder, listing: listing)) == "它带的是 \(carried),不归插件管,到「Agent 配置」里加。")
    }
}

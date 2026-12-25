import Foundation
import Testing
@testable import Plugins

/// 四个官方清单的原文(见 Fixtures/SOURCES.md),加上同一提交里的 skill 与命令文件名
private func official(_ folder: String, listing: [String]) throws -> PluginManifest {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent() // feat-test 读:Tests/PluginsTests/Fixtures/
    let root = tests.appendingPathComponent("Fixtures/\(folder)")
    var files = Dictionary(uniqueKeysWithValues: listing.map { ($0, "") })
    for path in [manifestPath, ".mcp.json"] {
        files[path] = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    return try parsed(FakeFolder(files: files).parse(folder))
}

private func skillFiles(_ names: [String]) -> [String] {
    names.map { "skills/\($0)/SKILL.md" }
}

struct OfficialManifestTests {
    @Test func slack() throws {
        let skills = ["block-kit", "create-slack-app", "deploy-slack-app", "slack-api", "slack-cli",
                      "slack-docs", "slack-messaging", "slack-search", "test-slack-app"]
        let plugin = try official("slack", listing: skillFiles(skills) + ["commands/standup.md"])
        #expect(plugin.name == "slack")
        #expect(plugin.title == "slack")
        #expect(plugin.version == "1.9.2")
        #expect(plugin.summary.hasPrefix("Slack AI tools"))
        #expect(plugin.parameters.isEmpty)
        #expect(plugin.services.isEmpty)
        #expect(plugin.servers == [PluginServer(name: "slack", transport: .http(url: "https://mcp.slack.com/mcp", headers: [:]),
                                                presetClientID: "1601185624273.8899143856786")])
        #expect(plugin.skills == skills.map { "skills/\($0)" })
        #expect(plugin.unsupported == ["commands"])
        #expect(plugin.notices == ["服务「slack」要用插件作者预先登记的应用登录,Vela 还不支持,登录不了。"])
    }

    @Test func atlassian() throws {
        let skills = ["assess-release", "catch-up", "triage-issue"]
        let plugin = try official("atlassian", listing: skillFiles(skills) + ["skills/README.md"])
        #expect(plugin.name == "atlassian")
        #expect(plugin.title == "Atlassian MCP")
        #expect(plugin.version == nil)
        #expect(plugin.parameters.isEmpty)
        #expect(plugin.servers == [PluginServer(name: "atlassian", transport: .http(url: "https://mcp.atlassian.com/v2/mcp", headers: [:]))])
        // 清单的 skills 与默认目录是同一个,只算一次
        #expect(plugin.skills == skills.map { "skills/\($0)" })
        #expect(plugin.unsupported.isEmpty)
        #expect(plugin.notices.isEmpty)
    }

    @Test func github() throws {
        let plugin = try official("github", listing: [])
        #expect(plugin.name == "github")
        #expect(plugin.servers == [PluginServer(name: "github", transport: .http(
            url: "https://api.githubcopilot.com/mcp/",
            headers: ["Authorization": "Bearer ${GITHUB_PERSONAL_ACCESS_TOKEN}"]
        ))])
        #expect(plugin.parameters == [PluginParameter.undeclared("GITHUB_PERSONAL_ACCESS_TOKEN")])
        #expect(plugin.parameters.first?.required == true)
        #expect(plugin.parameters.first?.sensitive == true)
        #expect(plugin.skills.isEmpty)
    }

    @Test func telegram() throws {
        let plugin = try official("telegram", listing: skillFiles(["access", "configure"]) + ["server.ts"])
        #expect(plugin.name == "telegram")
        #expect(plugin.version == "0.0.7")
        #expect(plugin.servers == [PluginServer(name: "telegram", transport: .stdio(
            command: "bun",
            arguments: ["run", "--cwd", "${CLAUDE_PLUGIN_ROOT}", "--shell=bun", "--silent", "start"],
            environment: [:]
        ))])
        #expect(plugin.parameters.isEmpty)
        #expect(plugin.skills == ["skills/access", "skills/configure"])
    }
}

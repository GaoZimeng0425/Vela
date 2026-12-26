import AgentCore
import Testing
@testable import Vela

/// MCP 换了定义、插件换了内容之后,「始终允许」里记的它们的工具要清掉
@MainActor
@Suite("重新加载配置:MCP 与插件的同意", .timeLimit(.minutes(1)))
struct ReloadConsentTests {
    private let rules: Set<String> = ["mcp-tool:a/b", "mcp-tool:c/d", "mcp-tool:plugin_box/rename_file", "script"]

    @Test("只清定义变了的 server 名下的,别的留着")
    func forgetsChangedServersOnly() async {
        let permissions = PermissionState(alwaysRules: rules)
        _ = await ConfigReloader.forgettingMCPConsent(permissions) {
            .init(configured: 1, disconnected: 0, problems: [], changedServers: ["a"])
        }
        #expect(permissions.alwaysRules == rules.subtracting(["mcp-tool:a/b"]))
    }

    @Test("插件重起之后清掉换过内容的插件的动作,MCP 与别的留着")
    func forgetsPluginConsentAfterReload() async {
        let permissions = PermissionState(alwaysRules: rules)
        let summary = await ConfigReloader.forgettingPluginConsent(permissions) { ("插件:box 已拉起", ["box"]) }
        #expect(summary == "插件:box 已拉起")
        #expect(permissions.alwaysRules == rules.subtracting(["mcp-tool:plugin_box/rename_file"]))
    }
}

import AgentCore
import Testing
@testable import Vela

/// MCP 重连、插件重起前后,对它们的工具的同意都要清掉
@MainActor
@Suite("重新加载配置:MCP 与插件的同意", .timeLimit(.minutes(1)))
struct ReloadConsentTests {
    @Test("重连前的与重连当口记下的都清掉,别的留着")
    func forgetsBeforeAndAfter() async {
        let book = ConversationBook()
        let tool = GateClass(key: "mcp-tool:a/b", scope: "工具")
        book.current.remember([tool, GateClass(key: "script", scope: "普通命令")], allowed: true)
        _ = await ConfigReloader.forgettingMCPConsent(book) {
            #expect(book.current.decision(for: tool.key) == nil)
            book.current.remember([tool], allowed: true) // 等重连的时候,旧 server 的卡被点了同意
            return .init(configured: 1, disconnected: 0, problems: [])
        }
        #expect(book.current.entries.map(\.key) == ["script"])
    }

    @Test("插件重起之后清掉对它动作的同意(重起当口点的也不留),MCP 与别的留着")
    func forgetsPluginConsentAfterReload() async {
        let book = ConversationBook()
        let tool = GateClass(key: "mcp-tool:plugin_box/rename_file", scope: "工具")
        let kept = [GateClass(key: "mcp-tool:a/b", scope: "工具"), GateClass(key: "script", scope: "普通命令")]
        book.current.remember([tool] + kept, allowed: true)
        let summary = await ConfigReloader.forgettingPluginConsent(book) {
            book.current.remember([tool], allowed: true)
            return "插件:box 已拉起"
        }
        #expect(summary == "插件:box 已拉起")
        #expect(book.current.entries.map(\.key).sorted() == ["mcp-tool:a/b", "script"])
    }
}

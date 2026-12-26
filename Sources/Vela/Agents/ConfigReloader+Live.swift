import AgentCore
import EventCore
import Foundation
import Session

extension ConfigReloader {
    static func forgettingMCPConsent(_ conversations: ConversationBook,
                                     reload: () async -> MCPMounting.ReloadReport) async -> MCPMounting.ReloadReport {
        conversations.forgetAll(prefix: "mcp-tool:") // server 换了,之前同意过的工具重问
        let report = await reload()
        conversations.forgetAll(prefix: "mcp-tool:") // 重连要等一会儿:这当口对旧 server 点的同意也不留
        return report
    }

    /// 插件重起完才清:在这之前点的同意是对旧插件的
    static func forgettingPluginConsent(_ conversations: ConversationBook,
                                        reload: () async -> String?) async -> String? {
        let summary = await reload()
        conversations.forgetAll(prefix: "mcp-tool:plugin_")
        return summary
    }

    /// 组装根用的接线:~/.vela 下的 agents、skills,MCP 重连,钩子规则重读,干活 Agent 换好后按全部类型换默认路由表与规则、装进 hub;
    /// 主 Agent 的配置也换(下一轮生效),挂了 MCP 的按新配置重新接工具目录
    static func live(mcp: MCPMounting, hooks: HookMounting,
                     makeWorker: @escaping @MainActor (AgentProfile) -> WorkerAgentRunner,
                     agents: AgentAssembly, mainLocal: @escaping @MainActor (AgentProfile) -> any ToolExecuting, triggers: TriggerSources,
                     routes: RouteTableLoader, plugins: PluginMounting, conversations: ConversationBook) -> ConfigReloader {
        ConfigReloader(.init(
            agentsDirectory: VelaHome.url("agents"), skillsDirectory: VelaHome.url("skills"),
            reloadMCP: { await forgettingMCPConsent(conversations) { await mcp.reload() } },
            reloadHooks: { hooks.reload() }, makeWorker: makeWorker,
            replaceWorkers: { runners in
                var routeProblem: String?
                let swap = await agents.replaceWorkers(runners) { kinds in
                    let outcome = await triggers.reloadWorkers(kinds)
                    // 没采用的那份照常经 TriggerSources 弹提示;摘要里也说一句
                    if let load = outcome.routes, load.origin == .previous,
                       let first = load.problems.first(where: { $0.severity == .error }) {
                        routeProblem = "\(routes.userTableName) 没采用,沿用上一份:\(first.message)"
                    } else if outcome.routes?.completed == true {
                        routeProblem = "\(routes.userTableName) 没写插件,按默认接上了"
                    }
                    return routes.current
                }
                return (swap, routeProblem)
            },
            replaceMain: { profile in agents.main.replace(profile) { mcp.tools(for: $0, local: mainLocal($0)) } },
            reloadPlugins: { await forgettingPluginConsent(conversations) { await plugins.reload() } }))
    }
}

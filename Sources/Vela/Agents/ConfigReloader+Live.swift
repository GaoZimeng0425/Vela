import AgentCore
import EventCore
import Foundation
import Session

extension ConfigReloader {
    /// server 定义变了或没了:清单里它的工具撤掉,同名的可能已是另一个东西。重连当口对旧 server 点的也一起撤
    static func forgettingMCPConsent(_ permissions: PermissionState,
                                     reload: () async -> MCPMounting.ReloadReport) async -> MCPMounting.ReloadReport {
        let report = await reload()
        report.changedServers.forEach { permissions.forgetAlways(prefix: "mcp-tool:\($0)/") }
        return report
    }

    /// 插件同理:重起完才撤,在这之前点的是对旧插件的
    static func forgettingPluginConsent(_ permissions: PermissionState,
                                        reload: () async -> (summary: String?, changed: Set<String>)) async -> String? {
        let result = await reload()
        result.changed.forEach { permissions.forgetAlways(prefix: "mcp-tool:plugin_\($0)/") }
        return result.summary
    }

    /// 组装根用的接线:~/.vela 下的 agents、skills,MCP 重连,钩子规则重读,干活 Agent 换好后按全部类型换默认路由表与规则、装进 hub;
    /// 主 Agent 的配置也换(下一轮生效),挂了 MCP 的按新配置重新接工具目录
    static func live(mcp: MCPMounting, hooks: HookMounting,
                     makeWorker: @escaping @MainActor (AgentProfile) -> WorkerAgentRunner,
                     agents: AgentAssembly, mainLocal: @escaping @MainActor (AgentProfile) -> any ToolExecuting, triggers: TriggerSources,
                     routes: RouteTableLoader, plugins: PluginMounting, permissions: PermissionState) -> ConfigReloader {
        ConfigReloader(.init(
            agentsDirectory: VelaHome.url("agents"), skillsDirectory: VelaHome.url("skills"),
            reloadMCP: { await forgettingMCPConsent(permissions) { await mcp.reload() } },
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
            reloadPlugins: {
                await forgettingPluginConsent(permissions) {
                    let summary = await plugins.reload()
                    return (summary, await plugins.takeRedefined())
                }
            }))
    }
}

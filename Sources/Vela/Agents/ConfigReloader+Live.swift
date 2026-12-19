import EventCore
import Foundation
import Session

extension ConfigReloader {
    /// 组装根用的接线:~/.vela 下的 agents、skills,MCP 重连,钩子规则重读,干活 Agent 换好后按全部类型换默认路由表与规则、装进 hub
    static func live(mcp: MCPMounting, hooks: HookMounting,
                     makeWorker: @escaping @MainActor (AgentProfile) -> WorkerAgentRunner,
                     agents: AgentAssembly, triggers: TriggerSources, routes: RouteTableLoader) -> ConfigReloader {
        ConfigReloader(.init(
            agentsDirectory: VelaHome.url("agents"), skillsDirectory: VelaHome.url("skills"),
            reloadMCP: { await mcp.reload() },
            reloadHooks: { await hooks.reload() }, makeWorker: makeWorker,
            replaceWorkers: { runners in
                var routeProblem: String?
                let swap = await agents.replaceWorkers(runners) { kinds in
                    let outcome = await triggers.reloadWorkers(kinds)
                    // 没采用的那份照常经 TriggerSources 弹提示;摘要里也说一句
                    if let load = outcome.routes, load.origin == .previous,
                       let first = load.problems.first(where: { $0.severity == .error }) {
                        routeProblem = "\(routes.userTableName) 没采用,沿用上一份:\(first.message)"
                    }
                    return routes.current
                }
                return (swap, routeProblem)
            }))
    }
}

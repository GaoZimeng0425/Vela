import AgentCore
import EventCore
import Foundation
import Session

extension ConfigReloader {
    /// 组装根用的接线:~/.vela 下的 agents、skills,MCP 重连,钩子规则重读,干活 Agent 换好后改 routes.json、按全部类型换校验规则、装进 hub;
    /// 主 Agent 的配置也换(下一轮生效),挂了 MCP 的按新配置重新接工具目录
    static func live(mcp: MCPMounting, hooks: HookMounting,
                     makeWorker: @escaping @MainActor (AgentProfile) -> any WorkerRunning,
                     agents: AgentAssembly, mainLocal: @escaping @MainActor (AgentProfile) -> any ToolExecuting, triggers: TriggerSources,
                     routes: RouteTableLoader, plugins: PluginMounting, models: ModelRuntime, feed: ChatFeed) -> ConfigReloader {
        ConfigReloader(.init(
            agentsDirectory: VelaHome.url("agents"), skillsDirectory: VelaHome.url("skills"),
            reloadMCP: { await mcp.reload() },
            reloadHooks: { hooks.reload() }, makeWorker: makeWorker,
            replaceWorkers: { runners in
                var routeProblem: String?
                let swap = await agents.replaceWorkers(runners) { kinds in
                    let outcome = await triggers.reloadWorkers(kinds)
                    // 没采用的那份照常经 TriggerSources 弹提示;摘要里也说一句
                    if let load = outcome.routes, load.origin != .user,
                       let first = load.problems.first(where: { $0.severity == .error }) {
                        let effect = load.origin == .previous ? "没采用,沿用上一份" : "没采用,Agent 功能停用"
                        routeProblem = load.origin == .missing ? first.message : "\(routes.userTableName) \(effect):\(first.message)"
                    }
                    return routes.current
                }
                return (swap, routeProblem)
            },
            replaceMain: { profile in
                models.mainChoice = AgentModelChoice(profile)
                feed.setContextWindow(models.contextWindow(for: models.mainChoice))
                return agents.main.replace(profile) { mcp.tools(for: $0, local: mainLocal($0)) }
            },
            reloadPlugins: { await plugins.reload() }, modelProblems: { models.problems(for: $0) }))
    }
}

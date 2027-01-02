import Foundation
import Session

/// 运行中重新加载配置(对话窗口的 /reload,ADR-0031):MCP、skill、干活 Agent、主 Agent 的配置,一次做完、合成一句摘要给用户看。
/// 几次重新加载排成一串:前一次没做完,后一次等它做完再开始(两次交错着换干活 Agent 会把节点接乱)
@MainActor
final class ConfigReloader {
    struct Parts {
        let agentsDirectory: URL
        let skillsDirectory: URL
        /// 现读 mcp.json、断开全部已开的 server
        let reloadMCP: @MainActor () async -> MCPMounting.ReloadReport
        /// 现读 hooks.json(ADR-0028 第 12 节)。挂着的钩子不在这时换:主 Agent 下一轮开头按新表重挂
        let reloadHooks: @MainActor () async -> HookMounting.Report
        /// 一份 profile 建一个干活 Agent(组装根接好模型、工具、MCP、skill)
        let makeWorker: @MainActor (AgentProfile) -> any WorkerRunning
        /// 换干活 Agent 与路由;`routeProblem`:摘要里要带上的一句路由说明——表没采用时
        let replaceWorkers: @MainActor ([any WorkerRunning]) async -> (swap: AgentAssembly.WorkerSwap, routeProblem: String?)
        /// 换主 Agent 的配置(ADR-0037 第 8 条,下一轮生效);交回与之前的是不是不一样
        let replaceMain: @MainActor (AgentProfile) async -> Bool
        /// 插件目录重扫、该起的起该停的停;返回摘要里的那一段,一个插件也没有为 nil
        var reloadPlugins: @MainActor () async -> String? = { nil }
        /// 配置里认不出的模型引用(ADR-0047):那份照用,模型退回全局,摘要里说原因
        var modelProblems: @MainActor ([AgentProfile]) -> [String] = { _ in [] }
    }

    private let parts: Parts
    private var tail: Task<String, Never>?
    /// 现在用着的那份 agent 配置(启动时读的,或最近一次重新加载读的)
    private var applied: AgentProfileStore.Loaded?
    private var watcher: ConfigFileWatcher?

    init(_ parts: Parts) {
        self.parts = parts
    }

    /// 重新加载一次,返回给用户看的摘要
    func reload() async -> String {
        let previous = tail
        let next = Task { @MainActor [self] in
            _ = await previous?.value
            return await run()
        }
        tail = next
        return await next.value
    }

    /// 盯住 agents 目录:配置被外部改了(用户手改、agent 替用户接 MCP)就自动重新加载,不用再打 /reload。
    /// `applied`:启动时读到的那份;`onReload` 收摘要。mcp.json 不用盯,每件任务开工时现读
    func startWatching(from applied: AgentProfileStore.Loaded, debounce: Duration = .milliseconds(500),
                       onReload: @escaping @MainActor (String) -> Void) {
        self.applied = applied
        let directory = parts.agentsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) // 没有目录就盯不上
        let watcher = ConfigFileWatcher(directory: directory, debounce: debounce) { [weak self] in
            Task { @MainActor in
                guard let summary = await self?.reloadIfChanged() else { return }
                onReload(summary)
            }
        }
        self.watcher?.stop()
        self.watcher = watcher
        watcher.start()
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
    }

    /// 读出来与用着的那份一样就不动(设置页保存自己会重新加载一次,目录跟着有动静)
    private func reloadIfChanged() async -> String? {
        _ = await tail?.value
        let directory = parts.agentsDirectory
        let loaded = await Task.detached { AgentProfileStore.load(from: directory) }.value
        return loaded == applied ? nil : await reload()
    }

    private func run() async -> String {
        let agentsDirectory = parts.agentsDirectory
        let skillsDirectory = parts.skillsDirectory
        // 读盘放后台,不卡主线程
        let (agents, skills) = await Task.detached {
            (AgentProfileStore.load(from: agentsDirectory), SkillLibrary.load(from: skillsDirectory))
        }.value
        applied = agents
        agents.problems.forEach { DebugLog.write("Agent 配置:\($0)") }
        skills.problems.forEach { DebugLog.write("Skill 没加载成:\($0)") }
        let mcp = await parts.reloadMCP()
        let hooks = await parts.reloadHooks()
        let (swap, routeProblem) = await parts.replaceWorkers(agents.profiles.map(parts.makeWorker))
        let mainChanged = await parts.replaceMain(agents.main)
        let plugins = await parts.reloadPlugins()
        let summary = Self.summary(mcp: mcp, hooks: hooks, skills: skills, agentProblems: agents.problems, swap: swap,
                                   routeProblem: routeProblem, mainChanged: mainChanged)
        let unknownModels = parts.modelProblems([agents.main] + agents.profiles)
        let text = ([summary, plugins].compactMap(\.self) + unknownModels).joined(separator: ";")
        DebugLog.write(text)
        return text
    }

    /// 摘要:「已重新加载:MCP …;钩子规则 …;skill …;Agent 配置 …」。问题只带第一条,其余见日志
    static func summary(mcp: MCPMounting.ReloadReport, hooks: HookMounting.Report, skills: SkillLibrary.Loaded,
                        agentProblems: [String], swap: AgentAssembly.WorkerSwap, routeProblem: String?, mainChanged: Bool) -> String {
        "已重新加载:" + [mcpPart(mcp), hookPart(hooks), skillPart(skills),
                    agentPart(agentProblems, swap: swap, routeProblem: routeProblem, mainChanged: mainChanged)].joined(separator: ";")
    }

    private static func hookPart(_ report: HookMounting.Report) -> String {
        var text = "钩子规则 \(report.rules) 条"
        if let first = report.problems.first {
            text += "(hooks.json 没采用,沿用上一份:\(first)\(more(report.problems)))"
        }
        return text
    }

    private static func mcpPart(_ report: MCPMounting.ReloadReport) -> String {
        var text = "MCP \(report.configured) 个 server"
        if let first = report.problems.first {
            text += "(mcp.json 没采用,沿用上一份:\(first)\(more(report.problems)))"
        }
        if report.disconnected > 0 { text += ",已断开 \(report.disconnected) 个,用到时按新配置重连" }
        return text
    }

    private static func skillPart(_ loaded: SkillLibrary.Loaded) -> String {
        let text = "skill \(loaded.skills.count) 个"
        guard let first = loaded.problems.first else { return text }
        return text + "(\(loaded.problems.count) 处问题:\(first))"
    }

    private static func agentPart(_ problems: [String], swap: AgentAssembly.WorkerSwap, routeProblem: String?, mainChanged: Bool) -> String {
        var notes: [String] = []
        if mainChanged { notes.append("主 Agent 的配置已换,下一轮生效") }
        if !swap.added.isEmpty { notes.append("新增 \(swap.added.joined(separator: "、"))") }
        if !swap.removed.isEmpty { notes.append("去掉 \(swap.removed.joined(separator: "、"))") }
        if !swap.kept.isEmpty {
            notes.append("\(swap.kept.joined(separator: "、")) 已从配置里去掉,但还有任务在跑,先留着,跑完后再重新加载才去掉")
        }
        if let first = problems.first {
            notes.append("\(problems.count) 处问题,相应文件没采用:\(first)\(more(problems))")
        }
        if let routeProblem { notes.append(routeProblem) }
        let text = "Agent 配置 \(swap.kinds.count) 份"
        return notes.isEmpty ? text : text + "(" + notes.joined(separator: ";") + ")"
    }

    private static func more(_ problems: [String]) -> String {
        problems.count > 1 ? ",另有 \(problems.count - 1) 处见日志" : ""
    }
}

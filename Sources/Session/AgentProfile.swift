import Foundation

/// 一个 agent 的定义(ADR-0016 的 AgentProfile;ADR-0024 4.1 第 2 条):系统提示词、能用哪些工具、看不看屏幕、
/// 同时能跑几个。它吃哪些事件不写在这里,写在路由表里——干活 Agent 的 `id` 就是路由表里的节点 id 与任务类型
/// (`task.<id>`)。内建的几份写在这里;用户在 `~/.vela/agents/<id>.json` 里定义新的一种,或同名覆盖内建的
/// (加载在组装根,ADR-0016 第 1 条)。
public struct AgentProfile: Sendable, Equatable {
    /// 节点 id / 任务类型(如 desktop)
    public let id: String
    /// 一句话说明这种活管什么(写进派活的工具定义,主 Agent 据此挑类型)
    public let summary: String
    public let systemPrompt: String
    /// 能用的工具名;nil = 全部执行工具
    public let toolNames: Set<String>?
    /// 按名引用的 skill(ADR-0016 第 3 条):开工时把正文接在系统提示词后面;空 = 没有引用
    public let skillNames: [String]
    /// 挂载的 MCP server(ADR-0018),按 `mcp.json` 里的名字:这些 server 的工具进这件 agent 的工具目录,
    /// 由 `toolNames` 与内建工具同一份白名单过滤。空 = 不挂
    public let mcpServers: [String]
    /// 每一步发请求前要不要采一次屏幕观察(连同状态块、前台轨迹)
    public let observesScreen: Bool
    /// 会动键鼠、抢前台:这类活全机同一时刻只跑一件——两个 agent 同时对同一块屏幕点击打字会互相干扰(4.2 第 5 条)
    public let usesScreen: Bool
    /// 这种活同时最多跑几件(4.2 第 5 条;默认 1)。usesScreen 的另受全机一件的限制
    public let maxConcurrent: Int

    public init(id: String, summary: String, systemPrompt: String, toolNames: Set<String>? = nil,
                observesScreen: Bool = true, usesScreen: Bool = true, maxConcurrent: Int = 1,
                skillNames: [String] = [], mcpServers: [String] = []) {
        self.id = id
        self.summary = summary
        self.systemPrompt = systemPrompt
        self.toolNames = toolNames
        self.skillNames = skillNames
        self.mcpServers = mcpServers
        self.observesScreen = observesScreen
        self.usesScreen = usesScreen
        self.maxConcurrent = max(1, maxConcurrent)
    }
}

extension AgentProfile {
    /// 内建的干活 Agent(按 id 排序)
    public static let builtinWorkers: [AgentProfile] = [desktop, rewrite]

    /// 按任务类型找内建的干活 Agent
    public static func worker(_ kind: String) -> AgentProfile? {
        builtinWorkers.first { $0.id == kind }
    }

    /// 电脑操作:全套执行工具、每步看屏幕(原单 agent 的主体,ADR-0024 4.2)
    public static let desktop = AgentProfile(
        id: "desktop",
        summary: "操作电脑:看屏幕、点击、打字、开关应用、跑命令、查文件",
        systemPrompt: WorkerPrompts.desktop)

    /// 改写选中的文字:只有 type_text、不看屏幕(原「改写选区快路径」改成的专用干活 Agent)
    public static let rewrite = AgentProfile(
        id: "rewrite",
        summary: "改写用户选中的那段文字并原地替换:任务说明里写明选中的原文和怎么改",
        systemPrompt: WorkerPrompts.rewrite,
        toolNames: ["type_text"],
        observesScreen: false)
}

extension AgentProfile {
    /// 只读规划档留下的工具(ADR-0025):看屏、读图、查控件、查应用、打开应用——打开只是把窗口换到前面,不改任何东西;
    /// 读图只读文件、不改它,把图发给视觉模型之前照样要放行(门控规则 7)。
    /// 没有沙箱,保证不了一条命令只读,所以 run_script 不在其中。其余工具这一档不给,连目录里都不出现
    public static let planningTools: Set<String> = ["look", "read_image", "find_control", "list_apps", "open_app"]
}

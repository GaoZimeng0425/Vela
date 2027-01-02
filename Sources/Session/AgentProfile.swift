import AgentCore
import Foundation

/// 看不看屏幕(每一步发请求前采不采观察,连同状态块、前台轨迹)。配置文件里写 true / false / "onDemand"
public enum ScreenObservation: Sendable, Equatable, ExpressibleByBooleanLiteral {
    /// 不看
    case never
    /// 按需:这次运行第一次用到屏幕(点击、打字、look、open_app……)之后的步才看——主 Agent 是长期对话,闲聊的轮不采屏
    case onDemand
    /// 每一步都看
    case everyStep

    public init(booleanLiteral value: Bool) { self = value ? .everyStep : .never }
}

/// 一个 agent 的定义(ADR-0016 的 AgentProfile;ADR-0024 4.1 第 2 条):系统提示词、能用哪些工具、看不看屏幕、
/// 同时能跑几个。它吃哪些事件不写在这里,写在路由表里——干活 Agent 的 `id` 就是路由表里的节点 id 与任务类型
/// (`task.<id>`)。运行时干活 Agent 的定义只来自 `~/.vela/agents/<id>.json`(ADR-0064);留在代码里生效的只有
/// 主 Agent(`main`,ADR-0037,可被 `main.json` 覆盖)与外部 agent(启动命令不进配置,ADR-0072)。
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
    /// 能用哪些插件(ADR-0045),按插件名:它能给这几个发事件。空 = 不用
    public let plugins: [String]
    /// 用哪个模型(`供应商名/模型名` 或模型名,ADR-0047);nil = 沿用全局决策模型
    public let model: String?
    /// 思考强度(ADR-0047);nil = 沿用全局
    public let effort: String?
    /// 看不看屏幕、什么时候看
    public let observesScreen: ScreenObservation
    /// 会动键鼠、抢前台:开工就占住屏幕,全机同一时刻只跑一件——两个 agent 同时对同一块屏幕点击打字会互相干扰(4.2 第 5 条)。
    /// false = 开工不占,第一次动屏幕时才占(主 Agent)
    public let usesScreen: Bool
    /// 这种活同时最多跑几件(4.2 第 5 条;默认 1)。usesScreen 的另受全机一件的限制
    public let maxConcurrent: Int
    /// 由外部编码 agent 干时,怎么拉起它(ADR-0072);nil = Vela 自己的循环。只有代码里的带它:
    /// 配置文件写得进,就等于沙箱里的命令能让 Vela 在沙箱外跑任意程序
    public let external: ExternalAgentCommand?

    public init(id: String, summary: String, systemPrompt: String, toolNames: Set<String>? = nil,
                observesScreen: ScreenObservation = .everyStep, usesScreen: Bool = true, maxConcurrent: Int = 1,
                skillNames: [String] = [], mcpServers: [String] = [], plugins: [String] = [], external: ExternalAgentCommand? = nil,
                model: String? = nil, effort: String? = nil) {
        self.model = model
        self.effort = effort
        self.external = external
        self.id = id
        self.summary = summary
        self.systemPrompt = systemPrompt
        self.toolNames = toolNames
        self.skillNames = skillNames
        self.mcpServers = mcpServers
        self.plugins = plugins
        self.observesScreen = observesScreen
        self.usesScreen = usesScreen
        self.maxConcurrent = max(1, maxConcurrent)
    }
}

extension AgentProfile {
    /// 新装出来有的干活 Agent(按 id 排序):代码里的外部 agent,加初始化写进用户目录的 desktop。
    /// 运行时不看这份清单(ADR-0064);主 Agent 不在其中,它在 `main`
    public static let builtinWorkers: [AgentProfile] = [claudeCode, desktop, opencode]

    /// 整个定义留在代码里的干活 Agent:用户文件只能改 summary 与 maxConcurrent
    public static let externalWorkers: [AgentProfile] = [claudeCode, opencode]

    /// 主 Agent 的 id:路由表里的主节点,也是它的配置文件名(`~/.vela/agents/main.json`)。组装根的路由规则从这里取
    public static let mainID = "main"

    /// 内建的主 Agent(ADR-0024 4.1 第 2 条、ADR-0037):与干活 Agent 同一种配置,`~/.vela/agents/main.json` 同名覆盖——
    /// 写了的字段换掉,没写的沿用这里。工具是组装根给它的那一套:与电脑操作干活 Agent 同一套执行工具,外加派活、停止任务、
    /// 翻记录、改长期记忆、取 skill 正文;`toolNames` 为 nil = 都给。屏幕按需看、第一次动它时才占(长期对话里大多数轮用不着屏幕)。
    /// 默认不整篇引用 skill、不挂 MCP server:要用就在配置里写上
    public static let main = AgentProfile(
        id: mainID,
        summary: "主 Agent:接用户的话与事件,自己动手,重活派出去,记下来",
        systemPrompt: MainAgentPrompt.text,
        observesScreen: .onDemand, usesScreen: false)

    /// 电脑操作的出厂模板:全套执行工具、每步看屏幕(原单 agent 的主体,ADR-0024 4.2)。只用于初始化与迁移
    public static let desktop = AgentProfile(
        id: "desktop",
        summary: "操作电脑:看屏幕、点击、打字、开关应用、跑命令、查文件",
        systemPrompt: WorkerPrompts.desktop)

    /// 出厂不再带的改写身份(ADR-0064 决定 8):只给迁移把旧的 `rewrite.json` 填全
    public static let retiredRewrite = AgentProfile(
        id: "rewrite",
        summary: "改写用户选中的那段文字并原地替换:任务说明里写明选中的原文和怎么改",
        systemPrompt: WorkerPrompts.rewrite,
        toolNames: ["type_text", MainAgentToolName.dispatchTask, MainAgentToolName.stopTask],
        observesScreen: false)

    public static let opencode = external("opencode", .init(
        name: "opencode", command: "opencode", arguments: ["acp"], install: "装法见 https://opencode.ai"))

    public static let claudeCode = external("claude-code", .init(
        name: "Claude Code", command: "claude-agent-acp", install: "在终端里运行 npm install -g @agentclientprotocol/claude-agent-acp"))

    private static func external(_ id: String, _ command: ExternalAgentCommand) -> AgentProfile {
        AgentProfile(
            id: id,
            summary: "让 \(command.name) 在一个代码目录里干活(改代码、跑测试、查仓库),用它自己的模型与账号;用户点名要它时用,必须带 folder",
            systemPrompt: "", toolNames: [], observesScreen: .never, usesScreen: false, maxConcurrent: 3, external: command)
    }
}

/// 怎么拉起一个外部编码 agent(说 Agent Client Protocol 的程序)
public struct ExternalAgentCommand: Sendable, Equatable {
    /// 给用户看的名字
    public let name: String
    public let command: String
    public let arguments: [String]
    /// 没装时告诉用户怎么装
    public let install: String

    public init(name: String, command: String, arguments: [String] = [], install: String) {
        self.name = name
        self.command = command
        self.arguments = arguments
        self.install = install
    }
}

extension AgentProfile {
    /// 只读规划档留下的工具(ADR-0025):看屏、读图、查控件、查应用、打开应用——打开只是把窗口换到前面,不改任何东西;
    /// 读图只读文件、不改它,把图发给视觉模型之前照样要放行(门控规则 7)。
    /// 搜索与读网页也只读(ADR-0048)。
    /// run_script 跑在只读沙箱里(第 11 节),连同等结果、停命令的两个。其余工具这一档不给,连目录里都不出现
    public static let planningTools: Set<String> = ["look", "read_image", "find_control", "list_apps", "open_app",
                                                    "web_search", "web_fetch", EventTools.list, EventTools.status,
                                                    "run_script", "wait_script", "stop_script"]
}

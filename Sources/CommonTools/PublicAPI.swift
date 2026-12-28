import AgentCore
import ComputerUse
import Foundation
import ScreenContext
import ShortcutsBridge
import WebAccess

// MARK: - 工具协议(值类型 ToolCall/ToolResult/ToolParam 定义在 AgentCore)

/// 一个本地工具:名字 + 描述 + 参数 schema(喂大脑原生 tool-use)+ 执行。
/// 高危判定不在工具上:由 AgentCore 门控规则表按工具名/参数裁决(ADR-0008)。
public protocol AgentTool: Sendable {
    var name: String { get }
    /// 一句话说明(原生 tool-use 的 function description)
    var description: String { get }
    /// 参数声明(空数组 = 无参工具)
    var parameters: [ToolParam] { get }
    /// 校验并执行;参数不合法返回 failure,绝不抛错(编排层好处理)。
    func execute(_ call: ToolCall) async -> ToolResult
    /// 能否中途打断。默认 false:GUI 动作一旦开始就做完;只读的(如 look)可设 true。
    var interruptible: Bool { get }
    /// 执行前要不要先看最新屏幕(ADR-0026 第 7 节)。默认要;只读工具与主 Agent 的工具声明不用。不下发给模型
    var needsFreshObservation: Bool { get }
    /// 能不能和别的调用同时跑。默认不能。不下发给模型
    var runsConcurrently: Bool { get }
}

extension AgentTool {
    public var spec: ToolSpec {
        ToolSpec(name: name, description: description, parameters: parameters,
                 needsFreshObservation: needsFreshObservation, runsConcurrently: runsConcurrently)
    }

    public var interruptible: Bool { false }
    public var needsFreshObservation: Bool { true }
    public var runsConcurrently: Bool { false }
}

// MARK: - 注册表

/// 工具注册表:按名字分发执行;`specs` 原样喂给模型。
/// 输入合成类工具共用 CGEvent 发射器;打字注入器经协议注入(依赖留在组装层)。
public struct ToolRegistry: ToolExecuting {
    private let tools: [String: any AgentTool]
    public let specs: [ToolSpec]

    public init(tools: [any AgentTool]) {
        self.tools = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        self.specs = tools.map(\.spec).sorted { $0.name < $1.name }
    }

    /// 全家桶(真机装配入口):九个动作工具 + wait_script 与 stop_script(等、停 run_script 放后台的命令)+ 可选的 look 与 read_image
    /// (给了视觉模型才有)与 find_control(给了查询器才有),web_search 与 web_fetch(给了联网才有)。
    /// 元素操作按 ref 走 `elements`(与传感器共享同一快照器);
    /// 全选/删除选中 = press_key cmd+a / delete;读窗口/找元素 = 每轮屏幕观察自带。
    public init(
        typing: TextTyping = RealKeyboardTyping(),
        poster: EventSynthesizing = CGEventPoster(),
        elements: any ElementResolving = EmptyElementTable(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner(),
        scripts: any ScriptRunning = ShellScriptRunner(),
        apps: any AppCataloging = SystemAppCatalog(),
        vision: (any LanguageModel)? = nil,
        screenshot: @escaping @Sendable () async -> Data? = { nil },
        finder: (@Sendable (String) async -> ControlSearch)? = nil,
        context: ContextState? = nil,
        foreground: ForegroundGuard = .inactive,
        background: any BackgroundActing = NoBackgroundActions(),
        appScreenshot: @escaping @Sendable (pid_t) async -> AppScreenshot? = { _ in nil },
        frontmostPID: (@Sendable () async -> pid_t?)? = nil,
        pointOwnerPID: (@Sendable (CGPoint) -> pid_t?)? = nil,
        windowCovers: (@Sendable (pid_t, CGPoint) -> Bool)? = nil,
        shown: ShownMark = ShownMark(),
        web: (@Sendable (WebUse) -> (any WebProvider)?)? = nil
    ) {
        // 点击、打字、按键、滚动默认在后台做,明说要前台才经前台守卫切过去;会操作界面的脚本也经它切;
        // look 按它判目标在不在后台;其余工具不挂
        var actions: [any AgentTool] = [
            ClickTool(poster: poster, elements: elements, frontmostPID: frontmostPID, pointOwnerPID: pointOwnerPID,
                      foreground: foreground, windowCovers: windowCovers),
            TypeTextTool(typing: typing, elements: elements, poster: poster, foreground: foreground, frontmostPID: frontmostPID),
            PressKeyTool(poster: poster, foreground: foreground, background: background),
            ScrollTool(poster: poster, elements: elements, foreground: foreground, background: background,
                       frontmostPID: frontmostPID, pointOwnerPID: pointOwnerPID, windowCovers: windowCovers),
            OpenAppTool(context: context, shown: shown),
            ListAppsTool(catalog: apps, context: context),
            QuitAppTool(catalog: apps),
            RunShortcutTool(runner: shortcuts),
            RunScriptTool(runner: scripts, foreground: foreground),
            WaitScriptTool(),
            StopScriptTool(),
        ]
        if let finder { actions.append(FindControlTool(find: finder, context: context)) } // 票 D1:定向查询
        let seeing: [any AgentTool] = vision.map {
            [LookTool(vision: $0, screenshot: screenshot, appScreenshot: appScreenshot, foreground: foreground),
             ReadImageTool(vision: $0)]
        } ?? []
        let online: [any AgentTool] = web.map { [WebSearchTool(provider: $0), WebFetchTool(provider: $0)] } ?? []
        self.init(tools: actions + seeing + online)
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let tool = tools[call.name] else {
            return .failure("未知工具:\(call.name)(目录:\(names.joined(separator: ",")))")
        }
        guard !tool.interruptible else { return await tool.execute(call) }
        // 一旦开始就跑完:GUI 动作半途而废比做完更糟,且注入/按键的时序 sleep
        // 在已取消任务里会变 no-op(⌘V 可能贴进旧剪贴板)。取消只在两步之间生效。
        // 例外是 interruptible 的工具(look、跑子进程的 run_shortcut / run_script):取消直接传进去。
        return await Task { await tool.execute(call) }.value
    }

    /// 已注册工具名(诊断/测试)。
    public var names: [String] { specs.map(\.name) }
}

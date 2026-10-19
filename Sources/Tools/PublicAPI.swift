import Foundation
import AgentCore
import ShortcutsBridge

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
}

extension AgentTool {
    public var spec: ToolSpec { ToolSpec(name: name, description: description, parameters: parameters) }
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

    /// 全家桶(真机装配入口);打字器/发射器/快捷指令可注入。
    public init(
        typing: TextTyping = RealKeyboardTyping(),
        poster: EventSynthesizing = CGEventPoster(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner()
    ) {
        self.init(tools: [
            OpenAppTool(),
            TypeTextTool(typing: typing),
            PressKeyTool(poster: poster),
            ClickTool(poster: poster),
            MoveMouseTool(poster: poster),
            ScrollTool(poster: poster),
            SelectAllTool(poster: poster),
            DeleteSelectionTool(poster: poster),
            ReadWindowTextTool(),
            RunShortcutTool(runner: shortcuts),
            FindElementsTool(),
            ClickElementTool(),
        ])
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let tool = tools[call.name] else {
            return .failure("未知工具:\(call.name)(目录:\(names.joined(separator: ",")))")
        }
        // 一旦开始就跑完:GUI 动作半途而废比做完更糟,且注入/按键的时序 sleep
        // 在已取消任务里会变 no-op(⌘V 可能贴进旧剪贴板)。取消只在两步之间生效。
        return await Task { await tool.execute(call) }.value
    }

    /// 已注册工具名(诊断/测试)。
    public var names: [String] { specs.map(\.name) }
}

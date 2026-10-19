import AppKit
import Foundation
import ScreenContext

// MARK: - AX 语义定位双工具(评审④:AX 优先,坐标点击降兜底)

/// 后端抽象(单测注入假;真实现走 ScreenContext.AXElementQuery)。
public protocol AXElementOperating: Sendable {
    /// 按条件找元素(前台窗口)。
    func find(role: String?, name: String?, value: String?) async -> [AXElementQuery.ElementInfo]
    /// 对最佳匹配执行点击/聚焦;nil = 没找到或不可激活。
    func activate(role: String?, name: String?, value: String?) async -> String?
}

/// 真实现:前台 app + AXElementQuery。
public struct RealAXElementOperator: AXElementOperating {
    public init() {}

    public func find(role: String?, name: String?, value: String?) async -> [AXElementQuery.ElementInfo] {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return [] }
        return AXElementQuery.findElements(pid: pid, filter: .init(role: role, name: name, value: value))
    }

    public func activate(role: String?, name: String?, value: String?) async -> String? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return AXElementQuery.activate(pid: pid, filter: .init(role: role, name: name, value: value))
    }
}

/// find_elements:列出前台窗口可交互元素(大脑先看有什么,再点)。
public struct FindElementsTool: AgentTool {
    public let name = "find_elements"
    public let risk = ToolRisk.safe
    public let description = "在前台窗口按条件找界面元素(按钮/输入框/链接等),返回元素清单(角色「名称」坐标)——点击前先用来定位"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "role", description: "元素角色,如 button/textfield/link/checkbox(可省)", required: false),
        ToolParam(type: "string", name: "name", description: "名称/文字包含匹配,如 搜索/发送(可省;至少给一个条件)", required: false),
        ToolParam(type: "string", name: "value", description: "值包含匹配(输入框内容等;可省)", required: false),
    ]

    private let axOperator: any AXElementOperating

    public init(axOperator: any AXElementOperating = RealAXElementOperator()) {
        self.axOperator = axOperator
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        let role = nonEmpty(action.args["role"])
        let name = nonEmpty(action.args["name"])
        let value = nonEmpty(action.args["value"])
        guard role != nil || name != nil || value != nil else {
            return .failure("find_elements 至少给一个条件(role/name/value)")
        }
        let elements = await axOperator.find(role: role, name: name, value: value)
        guard !elements.isEmpty else {
            return .failure("没找到匹配元素;换条件重试,或用 find_elements 不带条件看看窗口里有什么")
        }
        let lines = elements.enumerated()
            .map { "\($0.offset + 1). \(AXElementQuery.describe($0.element))" }
            .joined(separator: "\n")
        return .success(lines)
    }
}

/// click_element:语义点击(AXPress/聚焦;比坐标点击稳)。
public struct ClickElementTool: AgentTool {
    public let name = "click_element"
    public let risk = ToolRisk.safe
    public let description = "按语义点击界面元素(优先用这个,比坐标稳):匹配前台窗口的按钮/输入框/链接并点击或聚焦"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "元素名称/文字,如 搜索/登录/发送(推荐)", required: false),
        ToolParam(type: "string", name: "role", description: "元素角色,如 button/textfield(可省,配合 name 缩小范围)", required: false),
        ToolParam(type: "string", name: "value", description: "值匹配(可省)", required: false),
    ]

    private let axOperator: any AXElementOperating

    public init(axOperator: any AXElementOperating = RealAXElementOperator()) {
        self.axOperator = axOperator
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        let role = nonEmpty(action.args["role"])
        let name = nonEmpty(action.args["name"])
        let value = nonEmpty(action.args["value"])
        guard role != nil || name != nil || value != nil else {
            return .failure("click_element 至少给一个条件(name 或 role)")
        }
        if let outcome = await axOperator.activate(role: role, name: name, value: value) {
            return .success(outcome)
        }
        // 没找到或不可激活:给大脑明确的兜底指引(坐标 click 或先 find_elements)
        let found = await axOperator.find(role: role, name: name, value: value)
        return found.isEmpty
            ? .failure("没找到匹配元素;先用 find_elements 看窗口里有什么,或用坐标 click 兜底")
            : .failure("找到 \(AXElementQuery.describe(found[0])) 但无法通过辅助功能激活;用坐标 click(\(Int(found[0].center.x)),\(Int(found[0].center.y)))兜底")
    }
}

private func nonEmpty(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
    return s
}

import AgentCore
import Foundation
import ScreenContext

/// find_control(票 D1):按文字搜可操作控件。屏幕观察每轮只装得下一部分,
/// 大窗口(Xcode/浏览器)必然截断——与其让模型看全表,不如让它「搜」;命中带稳定 [eN]
/// 编号,直接 click/type_text(ocu query 同思路,Vela 的稳定编号是额外加成)。
public struct FindControlTool: AgentTool {
    public let name = "find_control"
    public let description = "按文字找屏幕上的可操作控件(屏幕观察被截断、控件没显示全时用)。返回带 [eN] 编号的控件,直接用编号 click/type_text。按钮文字/输入框提示语/输入框里的内容都搜得到;搜不到就换关键词"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "query", description: "要找的文字,如 发送/搜索/收件人"),
    ]
    /// 不改屏幕,不必先看最新观察;但用共享的快照器,不并行——一轮只做它一个(ADR-0026 第 7 节)
    public let needsFreshObservation = false

    private let find: @Sendable (String) async -> ControlSearch
    /// 状态块回执(状态块 v1):搜到的 ref 进 <vela:ctx>,后续轮直接引用(失效会报错)
    private let context: ContextState?

    public init(find: @escaping @Sendable (String) async -> ControlSearch, context: ContextState? = nil) {
        self.find = find
        self.context = context
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let query = nonEmpty(call.string("query")) else { return .failure("find_control 缺少关键词") }
        let search = await find(query)
        await context?.note(refs: search.elements.map { hit in
            ContextState.KnownRef(ref: hit.ref,
                                  label: String(hit.label.replacingOccurrences(of: "\n", with: " ").prefix(20)),
                                  source: query)
        })
        guard !search.elements.isEmpty else {
            return .success("没搜到「\(query)」:换个关键词(按钮上的字/输入框提示),或它可能不在前台窗口(用 look 看截图确认)")
        }
        let lines = search.elements.map { hit in
            let label = hit.label.replacingOccurrences(of: "\n", with: " ")
            let value = hit.value.isEmpty ? "" : "=「\(hit.value.prefix(40).replacingOccurrences(of: "\n", with: " "))」"
            let state = (hit.focused ? "* " : "") + (hit.selected ? "✓ " : "") // 与 [eN] 表同款:标记在编号前(评审复验 P2)
            let press = hit.pressable ? " [可press]" : ""
            return "\(state)[\(hit.ref)] \(AXSnapshot.Element.shortRole(hit.role))「\(label)」\(value)\(press)"
        }
        // 截断如实标注(评审 P1-1):收满上限/预算到点都可能还有
        let maybeMore = search.truncated ? "(可能不止这些——换更精确的关键词缩小范围)" : ""
        return .success("找到 \(search.elements.count) 个含「\(query)」的控件:\n"
            + lines.joined(separator: "\n") + maybeMore)
    }
}

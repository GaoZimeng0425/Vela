import SwiftUI

// MARK: - 自绘控件的状态(悬停、按下)

/// 自绘控件的状态(DESIGN.md「控件的状态」):悬停时在原来的底上再叠一层白,按下时整颗变淡,点不了的不响应。
/// 放行卡的按钮、对话窗口的权限档选择器与语音按钮、发送按钮、置顶与关闭共用这一份画法
enum ControlState {
    /// 按下时整颗的不透明度(DESIGN.md「胶囊按钮」;文档里的 pressed 条目是把它算进颜色后的结果)
    static let pressedOpacity: Double = 0.65

    /// 悬停时叠上去的那一层
    static let hoverFill = DesignTokens.Colors.fillHover
}

/// 把状态画在标签外面的一层:平素的底、悬停与「正选中着」时叠上的那一层、按下时的变淡。
/// `fill` 是平时的底;不给的是图标按钮,悬停时才出这一层底。
/// `isOn`:像下拉单开着这样「正选中着」的状态,样子与悬停相同
struct ControlStateBody<Label: View>: View {
    let label: Label
    var fill: Color? = nil
    var isOn = false
    let isPressed: Bool
    // 点没点不了从环境里读:按钮样式的配置里没有这一项
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        label
            .background(Capsule().fill(fill ?? .clear))
            .overlay(Capsule().fill(isOn || hovering ? ControlState.hoverFill : .clear))
            .opacity(isPressed ? ControlState.pressedOpacity : 1)
            .onHover { hovering = $0 && isEnabled }
            // 指针没挪开控件就点不了了(识别中的语音按钮、清空的发送按钮):收掉悬停
            .onChange(of: isEnabled) { _, enabled in if !enabled { hovering = false } }
    }
}

/// 胶囊按钮:底按 `fill` 画,悬停、按下与「正选中着」见 ControlStateBody。
/// 方形的点击区里胶囊就是圆,置顶、关闭这类图标按钮也用它
public struct CapsuleButtonStyle: ButtonStyle {
    /// 平时的底;nil 是没有底的图标按钮
    public var fill: Color? = nil
    public var isOn = false

    public init(fill: Color? = nil, isOn: Bool = false) {
        self.fill = fill
        self.isOn = isOn
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(label: configuration.label, fill: fill, isOn: isOn, isPressed: configuration.isPressed)
    }
}

/// 没有底的整行按钮的悬停(DESIGN.md「控件的状态」):指针在上面时字亮一档。
/// 轮的组头、工具组的组头、任务卡的收起行、步骤行用它;字色由它定,标签里不要再设
public struct HoverBrightenedText: ViewModifier {
    /// 平时的字色与悬停时的字色
    public var rest: HierarchicalShapeStyle = .secondary
    public var hover: HierarchicalShapeStyle = .primary
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    public init(rest: HierarchicalShapeStyle = .secondary, hover: HierarchicalShapeStyle = .primary) {
        self.rest = rest
        self.hover = hover
    }

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(hovering && isEnabled ? hover : rest)
            .onHover { hovering = $0 }
    }
}

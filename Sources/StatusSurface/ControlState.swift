import SwiftUI

// MARK: - 自绘控件的状态(悬停、按下)

/// 自绘控件的状态(DESIGN.md「控件的状态」):悬停时在原来的底上再叠一层填充,按下时整颗变淡,点不了的不响应。
/// 放行卡的按钮、对话窗口的权限档选择器与语音按钮、发送按钮、置顶与关闭共用这一份画法。
/// 胶囊按钮一律自绘,不用系统的 `.tint` 加 `.borderedProminent`(实测不生效)
enum ControlState {
    /// 按下时整颗的不透明度(DESIGN.md「胶囊按钮」;文档里的 pressed 条目是把它算进颜色后的结果。
    /// 文档按颜色算、这里整颗一起变淡,所以字会比文档里的 pressed 条目多透出一点底色)
    static let pressedOpacity: Double = 0.65

    /// 悬停时叠上去的那一层
    static let hoverFill = SurfaceColors.fillHover
}

/// 把状态画在标签外面的一层:平素的底、悬停与「正选中着」时叠上的那一层、按下时的变淡。
/// `fill` 是平时的底;不给的是图标按钮,悬停时才出这一层底。
/// `isOn`:像下拉单开着这样「正选中着」的状态,样子与悬停相同
struct ControlStateBody<Label: View>: View {
    let label: Label
    var fill: Color?
    var isOn = false
    let isPressed: Bool
    var shape = AnyShape(Capsule())
    // 现在点没点得了从环境里读:按钮样式的配置里没有这一项
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        label
            .background(shape.fill(fill ?? .clear))
            // 高亮在画的时候才看「现在点没点得了」:指针没挪开,控件从点不了变回能点,高亮自己回来
            .overlay(shape.fill(highlighted ? ControlState.hoverFill : .clear))
            .opacity(isPressed ? ControlState.pressedOpacity : 1)
            // 悬停与按下的变化做个短淡入
            .microInteractionAnimation(value: highlighted)
            .microInteractionAnimation(value: isPressed)
            .onHover { hovering = $0 }
    }

    /// 悬停着(而且点得了),或者像下拉单开着那样「正选中着」
    private var highlighted: Bool { isOn || (hovering && isEnabled) }
}

/// 胶囊按钮:底按 `fill` 画,悬停、按下与「正选中着」见 ControlStateBody。
/// 方形的点击区里胶囊就是圆,置顶、关闭这类图标按钮也用它
public struct CapsuleButtonStyle: ButtonStyle {
    /// 平时的底;nil 是没有底的图标按钮
    public var fill: Color?
    public var isOn = false

    public init(fill: Color? = nil, isOn: Bool = false) {
        self.fill = fill
        self.isOn = isOn
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(label: configuration.label, fill: fill, isOn: isOn, isPressed: configuration.isPressed)
    }
}

/// 列表里的一行:平时没有底,悬停与选中着时叠一层圆角方块
public struct RowButtonStyle: ButtonStyle {
    public var isOn: Bool

    public init(isOn: Bool = false) {
        self.isOn = isOn
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(label: configuration.label, isOn: isOn, isPressed: configuration.isPressed,
                         shape: AnyShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)))
    }
}

/// 组合按钮里的一格:状态只画在这一格里,外形由外层裁
public struct SegmentButtonStyle: ButtonStyle {
    public var fill: Color

    public init(fill: Color) {
        self.fill = fill
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(label: configuration.label, fill: fill, isPressed: configuration.isPressed, shape: AnyShape(Rectangle()))
    }
}

/// 没有底的整行按钮的悬停(DESIGN.md「控件的状态」):指针在上面时字从说明文字提到主色。
/// 轮的组头、任务卡的收起行、步骤行用它;字色由它定,标签里不要再设。
/// 工具组的组头自己留悬停状态,画同一个视觉(见 ChatView 的 ToolGroup)
public struct HoverBrightenedText: ViewModifier {
    /// 平时的字色与悬停时的字色
    public var rest: Color = SurfaceColors.secondaryText
    public var hover: Color = SurfaceColors.text
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    public init(rest: Color = SurfaceColors.secondaryText, hover: Color = SurfaceColors.text) {
        self.rest = rest
        self.hover = hover
    }

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(hovering && isEnabled ? hover : rest)
            .microInteractionAnimation(value: hovering && isEnabled)
            .onHover { hovering = $0 }
    }
}

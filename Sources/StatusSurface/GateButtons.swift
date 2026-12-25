import SwiftUI

// MARK: - 放行卡的按钮

/// 放行卡的一排按钮,几处共用:拒绝、始终允许、本次一直同意、放行,从左到右(ADR-0025)。一行放不下就排两行,次序不变,不截字。
/// 回车在哪儿都不放行:放行的可能是任意命令,不能当默认按钮(苹果规范 buttons.md › Role),要放行就点。
/// `shortcuts`:浮窗上 Esc 是拒绝;对话窗口里不挂,两件任务同时等放行时 Esc 给谁说不清
public struct GateButtons: View {
    let size: GateCardSize
    let shortcuts: Bool
    let deny: () -> Void
    /// 以下三项 nil 就不出那个按钮,都不挂快捷键
    let alwaysAllow: (() -> Void)?
    let conversation: (() -> Void)?
    let approve: (() -> Void)?

    public init(size: GateCardSize, shortcuts: Bool, deny: @escaping () -> Void,
                alwaysAllow: (() -> Void)?, conversation: (() -> Void)?, approve: (() -> Void)?) {
        self.size = size
        self.shortcuts = shortcuts
        self.deny = deny
        self.alwaysAllow = alwaysAllow
        self.conversation = conversation
        self.approve = approve
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                denyButton
                if alwaysAllow != nil || conversation != nil {
                    Spacer(minLength: 0)
                }
                alwaysButton
                conversationButton
                approveButton
            }
            VStack(alignment: .trailing, spacing: DesignTokens.Spacing.sm) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    denyButton
                    Spacer(minLength: 0)
                    alwaysButton
                }
                HStack(spacing: DesignTokens.Spacing.sm) {
                    conversationButton
                    approveButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var denyButton: some View {
        GateButton(role: .deny, size: size, shortcut: shortcuts ? .cancelAction : nil, action: deny)
    }

    @ViewBuilder private var alwaysButton: some View {
        if let alwaysAllow {
            GateButton(role: .alwaysAllow, size: size, action: alwaysAllow)
        }
    }

    @ViewBuilder private var conversationButton: some View {
        if let conversation {
            GateButton(role: .conversation, size: size, action: conversation)
        }
    }

    @ViewBuilder private var approveButton: some View {
        if let approve {
            GateButton(role: .approve, size: size, action: approve)
        }
    }
}

/// 放行卡上的一个按钮:带色的图标 + 主色的字 + 与图标同色的淡底(对话窗口里状态徽标的画法),不用实心块也不用描边,
/// 按下时整颗变淡,悬停时底再实一档。文案、图标、颜色按角色在这里定一次,几处不会走样
public struct GateButton: View {
    /// 四个按钮;卡上从左到右的次序在 `GateButtons` 里排
    public enum Role: CaseIterable {
        case deny
        case alwaysAllow
        case conversation
        case approve

        var title: String {
            switch self {
            case .deny: "拒绝"
            case .alwaysAllow: "始终允许"
            case .conversation: "本次一直同意"
            case .approve: "放行"
            }
        }

        var symbol: String {
            switch self {
            case .deny: "xmark"
            case .alwaysAllow: "checkmark.circle"
            case .conversation: "checkmark.bubble"
            case .approve: "checkmark"
            }
        }

        /// 悬停提示:记得住的两项说明记多久、在哪撤
        var help: String? {
            switch self {
            case .alwaysAllow: "以后同一条规则不再问;可以在设置的「始终允许」里撤销"
            case .conversation: "这场对话结束前同一类不再问;可以在设置的「始终允许」里撤销"
            case .deny, .approve: nil
            }
        }

        /// 图标的颜色;字一律是主色,染了色在浅色底上读不清
        var tint: AnyShapeStyle {
            switch self {
            case .deny: AnyShapeStyle(SurfaceColors.text)
            case .alwaysAllow: AnyShapeStyle(SurfaceColors.amberOnGlass)
            case .conversation, .approve: AnyShapeStyle(SurfaceColors.greenOnGlass)
            }
        }

        var fill: Color {
            switch self {
            case .deny, .conversation: SurfaceColors.fillHover
            case .alwaysAllow: SurfaceColors.amberTint
            case .approve: SurfaceColors.greenTint
            }
        }
    }

    let role: Role
    var size: GateCardSize = .regular
    /// 只有浮窗上的「拒绝」挂(Esc)
    var shortcut: KeyboardShortcut?
    let action: () -> Void

    public init(role: Role, size: GateCardSize = .regular, shortcut: KeyboardShortcut? = nil, action: @escaping () -> Void) {
        self.role = role
        self.size = size
        self.shortcut = shortcut
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label {
                Text(role.title)
            } icon: {
                Image(systemName: role.symbol).foregroundStyle(role.tint)
            }
        }
        .buttonStyle(GateCapsuleButton(fill: role.fill, size: size))
        .keyboardShortcut(shortcut)
        .modifier(GateHelp(text: role.help))
    }
}

/// 有文字才挂悬停提示
private struct GateHelp: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.help(text)
        } else {
            content
        }
    }
}

/// 胶囊按钮的画法:主色的字 + 淡淡一层底;悬停与按下见 ControlStateBody(DESIGN.md「胶囊按钮」「控件的状态」)
struct GateCapsuleButton: ButtonStyle {
    let fill: Color
    var size: GateCardSize = .regular

    func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(
            label: configuration.label
                .font(DesignTokens.Typography.label)
                .frame(height: size.buttonLabelHeight)
                .foregroundStyle(SurfaceColors.text)
                .padding(.horizontal, size.buttonHorizontalInset)
                .padding(.vertical, size.buttonVerticalInset),
            fill: fill, isPressed: configuration.isPressed)
    }
}

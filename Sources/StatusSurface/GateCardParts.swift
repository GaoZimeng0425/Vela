import SwiftUI

// MARK: - 放行卡的零件(浮窗的放行卡与对话窗口任务卡的放行条共用)

/// 放行卡在两处的号:状态浮窗上是常规号,对话窗口的任务卡上小一号。字号吃 DESIGN.md 的刻度(问的话 body、
/// 命令 mono、范围说明与按钮 label),留白、行距、定高只在这里定
public enum GateCardSize {
    case regular
    case compact

    /// 命令块的行距
    var commandLineSpacing: CGFloat { self == .regular ? 3 : 2 }
    /// 命令块四边的留白
    var blockInset: CGFloat { self == .regular ? 10 : 8 }
    /// 问的话、命令块、范围说明、按钮各行之间的间距;两处都按它排成一列
    public var rowSpacing: CGFloat { self == .regular ? 12 : 8 }
    /// 按钮里图标与文字这一行的定高(取整点:浮窗按内容的理想尺寸建窗、窗口尺寸取整,
    /// 内容高度带上零碎的小数时窗口和内容就对不上;图标在某些字号下带小数,行高跟着带小数)
    var buttonLabelHeight: CGFloat { self == .regular ? 16 : 15 }
    var buttonHorizontalInset: CGFloat { self == .regular ? 14 : 10 }
    var buttonVerticalInset: CGFloat { self == .regular ? 7 : 4 }
}

/// 放行理由给人看时的两段:问的话,与要执行的命令。只有跑脚本的放行带命令,规则表写成「问的话 + 换行 + 命令」
/// (见 AgentCore 的 Gate.swift);其余几类都是一句问话。两处共用这一份拆法
public struct GateReason: Equatable {
    public let question: String
    /// 这次放行没有命令时是 nil
    public let command: String?

    public init(_ reason: String) {
        let lines = reason.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        question = String(lines.first ?? "")
        let rest = lines.count > 1 ? String(lines[1]) : ""
        command = rest.isEmpty ? nil : rest
    }
}

/// 问的话 + 命令块:问的话用常规字,命令用等宽字放进浅色圆角块
public struct GateReasonText: View {
    public let reason: GateReason
    public var size: GateCardSize = .regular

    public init(_ reason: GateReason, size: GateCardSize = .regular) {
        self.reason = reason
        self.size = size
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: size.rowSpacing) {
            Text(reason.question)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            if let command = reason.command {
                Text(command)
                    .font(DesignTokens.Typography.mono)
                    .lineSpacing(size.commandLineSpacing)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(size.blockInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .fill(DesignTokens.Colors.fillHover))
            }
        }
    }
}

/// 「始终允许」管多大范围,点之前看得到(ADR-0025)。整句显示、不截断:范围看不全就不该点「始终」。
/// 字号两处同吃 caption 一档;`size` 参数收着不删:对话窗口任务卡传 `.compact`,签名稳住范围外的调用
public struct GateScopeText: View {
    public let scope: String
    public var size: GateCardSize = .regular

    public init(_ scope: String, size: GateCardSize = .regular) {
        self.scope = scope
        self.size = size
    }

    public var body: some View {
        Text("「始终允许」会记住:\(scope)")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 放行卡的一排按钮,两处共用:拒绝、始终允许、放行,从左到右(ADR-0025)。
/// `shortcuts`:浮窗上挂快捷键,回车放行、Esc 拒绝;对话窗口里不挂,输入框的回车、输入法上屏可能误放行,
/// 两件任务同时等放行时回车给谁也说不清
public struct GateButtons: View {
    let size: GateCardSize
    let shortcuts: Bool
    let deny: () -> Void
    /// nil:这条规则说不清范围,不出「始终允许」。它不挂快捷键,回车是「放行」,误触不该记成永久的
    let alwaysAllow: (() -> Void)?
    let approve: () -> Void

    public init(size: GateCardSize, shortcuts: Bool, deny: @escaping () -> Void,
                alwaysAllow: (() -> Void)?, approve: @escaping () -> Void) {
        self.size = size
        self.shortcuts = shortcuts
        self.deny = deny
        self.alwaysAllow = alwaysAllow
        self.approve = approve
    }

    public var body: some View {
        HStack(spacing: 8) {
            GateButton(role: .deny, size: size, shortcut: shortcuts ? .cancel : nil, action: deny)
            if let alwaysAllow {
                Spacer(minLength: 0)
                GateButton(role: .alwaysAllow, size: size, action: alwaysAllow)
            }
            GateButton(role: .approve, size: size, shortcut: shortcuts ? .approve : nil, action: approve)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 放行卡上的一个按钮:图标 + 文字 + 同色的字淡同色底的胶囊(对话窗口里状态徽标的画法),不用实心块也不用描边,
/// 按下时整颗变淡。文案、图标、颜色按角色在这里定一次,两处不会走样
public struct GateButton: View {
    /// 三个按钮;卡上从左到右的次序在 `GateButtons` 里排
    public enum Role: CaseIterable {
        case deny
        case alwaysAllow
        case approve

        var title: String {
            switch self {
            case .deny: "拒绝"
            case .alwaysAllow: "始终允许"
            case .approve: "放行"
            }
        }

        var symbol: String {
            switch self {
            case .deny: "xmark"
            case .alwaysAllow: "checkmark.circle"
            case .approve: "checkmark"
            }
        }

        var text: Color {
            switch self {
            case .deny: DesignTokens.Colors.primary
            case .alwaysAllow: DesignTokens.Colors.amber
            case .approve: DesignTokens.Colors.green
            }
        }

        var fill: Color {
            switch self {
            case .deny: DesignTokens.Colors.fillHover
            case .alwaysAllow: DesignTokens.Colors.amberTint
            case .approve: DesignTokens.Colors.greenTint
            }
        }
    }

    /// 快捷键,只有浮窗上挂
    public enum Shortcut {
        /// Esc
        case cancel
        /// 回车
        case approve

        var key: KeyboardShortcut {
            switch self {
            case .cancel: .cancelAction
            case .approve: .defaultAction
            }
        }
    }

    let role: Role
    var size: GateCardSize = .regular
    var shortcut: Shortcut?
    let action: () -> Void

    public init(role: Role, size: GateCardSize = .regular, shortcut: Shortcut? = nil, action: @escaping () -> Void) {
        self.role = role
        self.size = size
        self.shortcut = shortcut
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label(role.title, systemImage: role.symbol)
        }
        .buttonStyle(GateCapsuleButton(text: role.text, fill: role.fill, size: size))
        .keyboardShortcut(shortcut?.key)
        .modifier(GateHelp(text: role == .alwaysAllow ? "以后同一条规则不再问;可以在设置的「始终允许」里撤销" : nil))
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

/// 胶囊按钮的画法:同色的字 + 淡淡一层同色底,按下时整颗变淡
struct GateCapsuleButton: ButtonStyle {
    /// 按下时整颗的不透明度(DESIGN.md「胶囊按钮」;文档里的 pressed 条目是把它算进颜色后的结果)
    private static let pressedOpacity: Double = 0.65

    let text: Color
    let fill: Color
    var size: GateCardSize = .regular

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DesignTokens.Typography.label)
            .frame(height: size.buttonLabelHeight)
            .foregroundStyle(text)
            .padding(.horizontal, size.buttonHorizontalInset)
            .padding(.vertical, size.buttonVerticalInset)
            .background(Capsule().fill(fill))
            .opacity(configuration.isPressed ? Self.pressedOpacity : 1)
    }
}

import SwiftUI

// MARK: - 放行卡的按钮

/// 放行卡的一排按钮,几处共用:拒绝、始终允许、允许,从左到右(ADR-0025),等宽、占满整行。
/// 回车在哪儿都不放行:放行的可能是任意命令,不能当默认按钮(苹果规范 buttons.md › Role),要允许就点。
/// `shortcuts`:浮窗上 Esc 是拒绝;对话窗口里不挂,两件任务同时等放行时 Esc 给谁说不清
public struct GateButtons: View {
    let size: GateCardSize
    let shortcuts: Bool
    let deny: () -> Void
    /// nil = 高危,不出「始终允许」;它与「允许」都不挂快捷键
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
        FullWidthRow {
            GateButton(role: .deny, size: size, shortcut: shortcuts ? .cancelAction : nil, action: deny)
            if let alwaysAllow {
                GateButton(role: .alwaysAllow, size: size, action: alwaysAllow)
            }
            GateButton(role: .approve, size: size, action: approve)
        }
    }
}

/// 放行卡上的一个按钮:带色的图标 + 主色的字 + 与图标同色的淡底(对话窗口里状态徽标的画法),不用实心块也不用描边,
/// 按下时整颗变淡,悬停时底再实一档。文案、图标、颜色按角色在这里定一次,几处不会走样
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
            case .approve: "允许"
            }
        }

        var symbol: String {
            switch self {
            case .deny: "xmark"
            case .alwaysAllow: "checkmark.circle"
            case .approve: "checkmark"
            }
        }

        /// 悬停提示:记得住的那项说明管多久、在哪撤
        var help: String? {
            switch self {
            case .alwaysAllow: "以后同类不再问;可以在设置的「始终允许」里撤销"
            case .deny, .approve: nil
            }
        }

        /// 图标的颜色;字一律是主色,染了色在浅色底上读不清
        var tint: AnyShapeStyle {
            switch self {
            case .deny: AnyShapeStyle(SurfaceColors.text)
            case .alwaysAllow: AnyShapeStyle(SurfaceColors.amberOnGlass)
            case .approve: AnyShapeStyle(SurfaceColors.greenOnGlass)
            }
        }

        var fill: Color {
            switch self {
            case .deny: SurfaceColors.fillHover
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
        .buttonStyle(GateBlockButton(fill: role.fill, size: size))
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

/// 卡底按钮的画法:圆角方块,主色的字 + 淡淡一层底,给多宽占多宽;悬停与按下见 ControlStateBody(DESIGN.md「卡底按钮」「控件的状态」)
struct GateBlockButton: ButtonStyle {
    let fill: Color
    var size: GateCardSize = .regular

    func makeBody(configuration: Configuration) -> some View {
        ControlStateBody(
            label: configuration.label
                .font(DesignTokens.Typography.label)
                .frame(height: size.buttonLabelHeight)
                .foregroundStyle(SurfaceColors.text)
                .padding(.horizontal, size.buttonHorizontalInset)
                .padding(.vertical, size.buttonVerticalInset)
                .frame(maxWidth: .infinity),
            fill: fill, isPressed: configuration.isPressed,
            shape: AnyShape(RoundedRectangle(cornerRadius: size.buttonRadius, style: .continuous)))
    }
}

/// 卡底的一排按钮:每个一样宽,合起来占满整行。按最宽的那个分,一行放不下时最后一个换到下一行、独占一行;次序不变,不截字
struct FullWidthRow: Layout {
    private let spacing = DesignTokens.Spacing.sm

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let widest = ideal.map(\.width).max() ?? 0, height = ideal.map(\.height).max() ?? 0
        let given = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let width = max(given ?? oneLine(widest, subviews.count), widest)
        let rows = CGFloat(rows(subviews.count, widest: widest, in: width).count)
        return CGSize(width: width, height: rows * height + max(0, rows - 1) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let rows = rows(subviews.count, widest: widest, in: bounds.width)
        let height = (bounds.height - CGFloat(rows.count - 1) * spacing) / CGFloat(rows.count)
        for (line, row) in rows.enumerated() {
            let width = (bounds.width - CGFloat(row.count - 1) * spacing) / CGFloat(row.count)
            for (column, index) in row.enumerated() {
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * (width + spacing),
                                                  y: bounds.minY + CGFloat(line) * (height + spacing)),
                                      proposal: ProposedViewSize(width: width, height: height))
            }
        }
    }

    private func oneLine(_ widest: CGFloat, _ count: Int) -> CGFloat {
        CGFloat(count) * widest + CGFloat(max(0, count - 1)) * spacing
    }

    private func rows(_ count: Int, widest: CGFloat, in width: CGFloat) -> [Range<Int>] {
        count < 2 || oneLine(widest, count) <= width ? [0..<count] : [0..<(count - 1), (count - 1)..<count]
    }
}

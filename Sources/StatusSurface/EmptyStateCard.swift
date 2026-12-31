import SwiftUI

/// 空白页(DESIGN.md「空白页」):整页、整张清单里什么都没有时,正中一张卡——上面一枚图标,下面一句这里会出现什么。
/// 用法是盖在滚动区上(`.overlay`),横竖都居中;它不接鼠标,底下照样能滚、能拖窗口
public struct EmptyStateCard: View {
    /// 卡最宽多少:一行二十来个字,再宽就不像一张卡了;窗口窄时跟着收
    private static let maxWidth: CGFloat = 320
    private let icon: String
    private let text: String

    /// `icon` 是 SF Symbols 的名字
    public init(icon: String, text: String) {
        self.icon = icon
        self.text = text
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        VStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: icon).font(DesignTokens.Typography.iconLg)
                .accessibilityHidden(true)
            Text(text).font(DesignTokens.Typography.body)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(SurfaceColors.secondaryText)
        .padding(DesignTokens.Spacing.xxl)
        .frame(maxWidth: Self.maxWidth)
        .background(shape.fill(SurfaceColors.fill))
        .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .allowsHitTesting(false)
    }
}

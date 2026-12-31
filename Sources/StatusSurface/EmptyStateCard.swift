import SwiftUI

/// 空白页(DESIGN.md「空白页」):整页、整张清单里什么都没有时,正中一张卡——上面一枚图标,下面一句这里会出现什么。
/// 用法是盖在滚动区上(`.overlay`),默认宽高都铺满;要定宽、定高就给 `width`、`height`,
/// 给了的那一边居中。离窗口边多远由用的地方留,与那里的清单对齐。它不接鼠标,底下照样能滚、能拖窗口
public struct EmptyStateCard: View {
    private let icon: String
    private let text: String
    private let width: CGFloat?
    private let height: CGFloat?

    /// `icon` 是 SF Symbols 的名字;`width`、`height` 不给就铺满,给了的在窗口更小时跟着收
    public init(icon: String, text: String, width: CGFloat? = nil, height: CGFloat? = nil) {
        self.icon = icon
        self.text = text
        self.width = width
        self.height = height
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
        .frame(maxWidth: width ?? .infinity, maxHeight: height ?? .infinity)
        .background(shape.fill(SurfaceColors.fill))
        .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        .allowsHitTesting(false)
    }
}

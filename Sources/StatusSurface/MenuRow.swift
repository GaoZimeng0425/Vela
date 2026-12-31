import SwiftUI

/// 一行可选的东西(输入卡片弹出的下拉单、问卡的选项)共用的尺寸与高亮
public enum MenuRow {
    /// 高亮的圆角:与外壳同心(外壳的圆角减去内缩)
    static let radius = RaisedGlassCard.radius - DesignTokens.Spacing.sm
    /// 左右内边距
    public static let sideInset: CGFloat = 10
    /// 上下内边距
    public static let verticalInset = DesignTokens.Spacing.sm
    /// 图标与文字、名称与说明之间的空
    public static let spacing = DesignTokens.Spacing.md
}

/// 一行的高亮底(悬停与上下键共用同一行)
public struct MenuRowHighlight: View {
    let isOn: Bool

    public init(isOn: Bool) { self.isOn = isOn }

    public var body: some View {
        RoundedRectangle(cornerRadius: MenuRow.radius, style: .continuous)
            .fill(isOn ? SurfaceColors.fillHover : .clear)
    }
}

extension View {
    /// 一行的内边距、高亮与点击区
    func menuRow(isOn: Bool) -> some View {
        padding(.vertical, MenuRow.verticalInset)
            .padding(.horizontal, MenuRow.sideInset)
            .background(MenuRowHighlight(isOn: isOn))
            .contentShape(Rectangle())
    }
}

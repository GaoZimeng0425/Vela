import SwiftUI

// MARK: - 玻璃卡材质

/// 玻璃卡:全应用同一张方子(DESIGN.md「玻璃怎么画」)——薄材质、中性黑的纵深渐变、顶边一道高光、一圈细边、柔和投影。
/// 状态浮窗、对话窗口、任务面板都用它,只差圆角:窗口级的大卡 30,浮在桌面上的小卡 24(默认)。
/// 深色口径:宿主装配处固定注入 `.environment(\.colorScheme, .dark)`,材质不随系统外观漂
public struct GlassCard: ViewModifier {
    /// 投影半径与下移量(卡外出血按它们留,见 CaptionSurfaceView.bleed)
    public static let shadowRadius: CGFloat = 24
    public static let shadowOffsetY: CGFloat = 10
    /// 投影的颜色:黑 50%,只用来把玻璃和身后分开(DESIGN.md「投影」)
    public static let shadowColor = Color.black.opacity(0.5)
    /// 卡顶那道高光两端内缩的量
    private static let highlightInset: CGFloat = 10

    public var radius: CGFloat
    /// 投影由谁画:状态浮窗自己画(窗口按投影留了出血);对话窗口与任务面板是透明窗口,
    /// 系统本来就跟着卡片轮廓画阴影,这里再画一遍会被窗口边缘切掉、只在卡底留下一圈压暗
    public var castsShadow: Bool

    /// - Parameters:
    ///   - radius: 默认是浮在桌面上的小卡那一档;窗口级的大卡传 `DesignTokens.Radius.window`
    ///   - castsShadow: 自己画投影(默认);窗口已经带了系统阴影的传 `false`
    public init(radius: CGFloat = DesignTokens.Radius.xl, castsShadow: Bool = true) {
        self.radius = radius
        self.castsShadow = castsShadow
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            // 整叠裁进同一个圆角:哪一层都出不了卡的边
            let card = ZStack {
                shape.fill(.ultraThinMaterial)
                // 纵深:上浅下深,像一块有厚度的玻璃
                LinearGradient(colors: [DesignTokens.Colors.Glass.shadeTop, DesignTokens.Colors.Glass.shadeBottom],
                               startPoint: .top, endPoint: .bottom)
                // 顶部 1pt 高光:玻璃边界的「受光感」
                LinearGradient(colors: [DesignTokens.Colors.Glass.highlight, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 1)
                    .padding(.horizontal, Self.highlightInset)
                    .frame(maxHeight: .infinity, alignment: .top)
                shape.strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1)
            }
            .clipShape(shape)
            if castsShadow {
                card.shadow(color: Self.shadowColor, radius: Self.shadowRadius, y: Self.shadowOffsetY)
            } else {
                card
            }
        }
    }
}

/// 浮在玻璃上的卡(DESIGN.md 的第 2 层):对话窗口的输入卡片用它。底下压着滚过的内容,
/// 与玻璃面同一种薄材质(身后的桌面透过它看得见),叠色比它所在处的玻璃浅一档、亮一点,投影小一号。从输入卡片弹出的下拉单
/// (权限档菜单、命令弹窗)也用它,圆角取 md 档。
/// 这层材质只取窗口后面的内容,取不到同一扇窗口里压在它下面的消息(2026-12-17 实测;材质换薄、叠色调淡、
/// 窗口底玻璃退回 AppKit 都试过),所以滚到它下面的内容一概透不出来,靠系统的滚动边缘过渡糊开。
/// 下拉单压在消息上时也是这样:窗口里的消息透不上来,不会透字;身后的桌面会糊着透出一点,和输入卡片一样
public struct RaisedGlassCard: ViewModifier {
    public static let shadowRadius: CGFloat = 10
    public static let shadowOffsetY: CGFloat = 4
    /// 投影的颜色:黑 18%
    public static let shadowColor = Color.black.opacity(0.18)

    public var radius: CGFloat

    public init(radius: CGFloat = DesignTokens.Radius.xl) {
        self.radius = radius
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            // 整叠裁进同一个圆角:哪一层都出不了卡的边
            ZStack {
                shape.fill(.ultraThinMaterial)
                LinearGradient(colors: [DesignTokens.Colors.Glass.raisedTop, DesignTokens.Colors.Glass.raisedBottom],
                               startPoint: .top, endPoint: .bottom)
                shape.strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1)
            }
            .clipShape(shape)
            .shadow(color: Self.shadowColor, radius: Self.shadowRadius, y: Self.shadowOffsetY)
        }
    }
}

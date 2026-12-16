import SwiftUI

// MARK: - 色彩令牌(墨玻璃 + 琥珀声纹;禁紫系,琥珀=录音能量隐喻)
// 琥珀与绿对外公开:对话窗口里任务卡的放行条与放行卡用同一种颜色,两处的按钮会在屏上同时出现

public let voiceAmber = Color(red: 1.00, green: 0.70, blue: 0.25)   // #FFB340
public let approveGreen = Color(red: 0.19, green: 0.82, blue: 0.35) // #30D158
let alertRed = Color(red: 1.00, green: 0.27, blue: 0.23)     // #FF453A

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
            let card = ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        // 纵深:上浅下深,像一块有厚度的玻璃
                        LinearGradient(colors: [DesignTokens.Colors.Glass.shadeTop, DesignTokens.Colors.Glass.shadeBottom],
                                       startPoint: .top, endPoint: .bottom)
                            .clipShape(shape)
                    }
                    .overlay(alignment: .top) {
                        // 顶部 1pt 高光:玻璃边界的「受光感」
                        LinearGradient(colors: [DesignTokens.Colors.Glass.highlight, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 1)
                            .padding(.horizontal, Self.highlightInset)
                    }
                shape.strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1)
            }
            if castsShadow {
                card.shadow(color: Self.shadowColor, radius: Self.shadowRadius, y: Self.shadowOffsetY)
            } else {
                card
            }
        }
    }
}

/// 浮在玻璃上的卡(DESIGN.md 的第 2 层):对话窗口的输入卡片用它。底下压着滚过的内容,
/// 所以材质更实一层(常规材质)、压得更暗,投影也小一号。下拉单不用它——菜单的底不透明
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
            shape
                .fill(.regularMaterial)
                .overlay {
                    LinearGradient(colors: [DesignTokens.Colors.Glass.raisedTop, DesignTokens.Colors.Glass.raisedBottom],
                                   startPoint: .top, endPoint: .bottom)
                }
                .overlay(shape.strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1))
                .shadow(color: Self.shadowColor, radius: Self.shadowRadius, y: Self.shadowOffsetY)
        }
    }
}

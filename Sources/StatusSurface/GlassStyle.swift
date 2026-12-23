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

/// 浮在玻璃上的层(DESIGN.md 的第 2 层):对话窗口的输入卡片,和从它弹出的下拉单(权限档下拉单、命令弹窗)。
/// 底是系统的 Liquid Glass:它取得到同一扇窗口里压在下面的内容(滚过的消息糊着透上来),`.ultraThinMaterial` 取不到,
/// 只取窗口后面的桌面,再压一层黑就是独立的一块深灰。边、受光与投影都由系统画,这里不再叠颜色、不描边、不另画投影。
/// 圆角只在这里定:输入卡片与下拉单是同一个模块,圆角一致
public struct RaisedGlassCard: ViewModifier {
    public nonisolated static let radius = DesignTokens.Radius.xl
    public nonisolated static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    public init() {}

    public func body(content: Content) -> some View {
        content.glassEffect(.regular, in: Self.shape)
    }
}

/// 条(对话窗口的顶栏、设置窗口的标题栏)底下的一层:系统的 Liquid Glass,往下渐渐没入。内容滚到条底下时先糊开、再淡掉,没有边。
/// macOS 27 自带的滚动边缘过渡不够用(27.3 实测):它在条的下沿齐齐切断,还画一道 0.5pt 的线,
/// `scrollEdgeEffectStyle` 的几种样式、`scrollEdgeEffectHidden`、窗口的 `titlebarSeparatorStyle` 都去不掉
public struct FadingBarGlass: View {
    /// 从实到虚的那一段有多高
    private static let fade = DesignTokens.Spacing.xl
    /// 伸到条的下沿以下多少:够把边化开,又不罩住紧挨着条的第一行字
    private static let overhang = DesignTokens.Spacing.sm
    /// 玻璃的四边再往外伸一截:系统给玻璃画的亮边落在看得见的范围外面
    private static let rim = DesignTokens.Spacing.xxl

    public init() {}

    public var body: some View {
        Color.clear
            .glassEffect(.regular, in: Rectangle().inset(by: -Self.rim))
            .padding(.bottom, -Self.overhang)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                }
                .padding(.bottom, -Self.overhang)
            }
            .allowsHitTesting(false)
    }
}

import SwiftUI

// MARK: - 玻璃卡材质

/// 玻璃卡:全应用同一张方子(DESIGN.md「玻璃怎么画」)——厚材质、一圈细边、柔和投影,深色下再叠中性黑的纵深渐变与顶边一道高光。
/// 状态浮窗、对话窗口、任务面板都用它,只差圆角:窗口级的大卡 30,浮在桌面上的小卡 24(默认)。
/// 跟着系统的深浅色走;系统开了「降低透明度」或「增强对比度」时换成不透明的底、加重的边
public struct GlassCard: ViewModifier {
    /// 投影半径与下移量(卡外出血按它们留,见 CaptionSurfaceView.bleed)
    public static let shadowRadius: CGFloat = 24
    public static let shadowOffsetY: CGFloat = 10
    /// 卡顶那道高光两端内缩的量
    private static let highlightInset: CGFloat = 10

    public var radius: CGFloat
    /// 投影由谁画:状态浮窗自己画(窗口按投影留了出血);对话窗口与任务面板是透明窗口,
    /// 系统本来就跟着卡片轮廓画阴影,这里再画一遍会被窗口边缘切掉、只在卡底留下一圈压暗
    public var castsShadow: Bool
    @Environment(\.glassIsOpaque) private var isOpaque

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
                if isOpaque {
                    shape.fill(SurfaceColors.Glass.opaque)
                } else {
                    shape.fill(.ultraThickMaterial)
                    // 纵深:上浅下深,像一块有厚度的玻璃(浅色下是透明的)
                    LinearGradient(colors: [SurfaceColors.Glass.shadeTop, SurfaceColors.Glass.shadeBottom],
                                   startPoint: .top, endPoint: .bottom)
                    // 顶部 1pt 高光:玻璃边界的「受光感」
                    LinearGradient(colors: [SurfaceColors.Glass.highlight, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 1)
                        .padding(.horizontal, Self.highlightInset)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                shape.strokeBorder(isOpaque ? SurfaceColors.Glass.opaqueEdge : SurfaceColors.edge, lineWidth: 1)
            }
            .clipShape(shape)
            if castsShadow {
                card.shadow(color: SurfaceColors.Glass.shadow, radius: Self.shadowRadius, y: Self.shadowOffsetY)
            } else {
                card
            }
        }
    }
}

/// 浮在玻璃上的层(DESIGN.md 的第 2 层):对话窗口的输入卡片,和从它弹出的下拉单(权限档下拉单、命令弹窗)。
/// 底是系统的 Liquid Glass:它取得到同一扇窗口里压在下面的内容(滚过的消息糊着透上来),材质取不到,
/// 只取窗口后面的桌面。边、受光与投影都由系统画,这里不再叠颜色、不描边、不另画投影。
/// 玻璃要换成不透明的时候(见 `glassIsOpaque`)它也换:撤掉系统玻璃,底与边同 GlassCard,两层靠加重的边分开。
/// 圆角只在这里定:输入卡片与下拉单是同一个模块,圆角一致
public struct RaisedGlassCard: ViewModifier {
    public nonisolated static let radius = DesignTokens.Radius.xl
    public nonisolated static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    @Environment(\.glassIsOpaque) private var isOpaque

    public init() {}

    public func body(content: Content) -> some View {
        content
            .background {
                if isOpaque {
                    Self.shape.fill(SurfaceColors.Glass.opaque)
                    Self.shape.strokeBorder(SurfaceColors.Glass.opaqueEdge, lineWidth: 1)
                }
            }
            // 换样式而不是换一棵视图:开着窗口切换这个设置时,卡里的输入框不重建
            .glassEffect(isOpaque ? .identity : .regular, in: Self.shape)
    }
}

extension EnvironmentValues {
    /// 玻璃要不要换成不透明的底:系统开了「降低透明度」或「增强对比度」(系统设置 → 辅助功能 → 显示)
    var glassIsOpaque: Bool {
        accessibilityReduceTransparency || colorSchemeContrast == .increased
    }
}

import AppKit
import SwiftUI

// MARK: - 窗口的底

/// 所有窗口与卡的底,全应用同一张方子(DESIGN.md「玻璃面怎么画」):系统的 Liquid Glass,上面压一层中性色(深色黑、浅色白)。
/// 只有玻璃时读不清字:深色、白桌面上主文字只有 3.2 比 1,浅色、黑桌面上状态图标不到 3。用玻璃自带的 `tint` 压不住,深色下只有 2.3–2.7。
/// 玻璃画在内容的背后,不套在内容上:套上去,系统会把里面的字也换成它自己的浓淡。
/// 系统开了「降低透明度」或「增强对比度」时换成不透明的窗口底色
private struct GlassBase<Outline: InsettableShape>: View {
    let outline: Outline
    /// 压的那层从边上让进来多少:让出来的一圈是系统玻璃自己的受光
    var rim: CGFloat = 0
    @Environment(\.glassIsOpaque) private var isOpaque

    var body: some View {
        if isOpaque {
            outline.fill(SurfaceColors.Glass.opaque)
        } else {
            Color.clear.glassEffect(.regular, in: outline)
            outline.inset(by: rim).fill(SurfaceColors.Glass.veil)
        }
    }
}

/// 玻璃卡:自己画圆角的窗口与浮窗(状态浮窗、对话窗口、任务面板、指点工具栏)的底,画法见 `GlassBase`。
/// 只差圆角:窗口级的大卡 30,浮在桌面上的小卡 24(默认)。换成不透明的底时另加一圈重的边
public struct GlassCard: ViewModifier {
    /// 投影半径与下移量(卡外出血按它们留,见 CaptionSurfaceView.bleed)
    public static let shadowRadius: CGFloat = 24
    public static let shadowOffsetY: CGFloat = 10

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
            let card = ZStack {
                GlassBase(outline: shape, rim: 1)
                if isOpaque { shape.strokeBorder(SurfaceColors.Glass.opaqueEdge, lineWidth: 1) }
            }
            if castsShadow {
                card.shadow(color: SurfaceColors.Glass.shadow, radius: Self.shadowRadius, y: Self.shadowOffsetY)
            } else {
                card
            }
        }
    }
}

/// 系统窗口(设置窗口)的底:同一张方子铺满整扇窗,连标题栏在内;圆角、边与投影是系统窗口自己的。
/// 窗口自己的底要撤掉,玻璃才取得到桌面;里面的滚动视图也不能再有自己的底(`scrollContentBackground(.hidden)`)
public struct WindowGlass: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content.background {
            ZStack { GlassBase(outline: Rectangle()) }
                .background(WindowClearer())
                .ignoresSafeArea()
        }
    }
}

/// 撤掉所在窗口自己的底
private struct WindowClearer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Clearer() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Clearer: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isOpaque = false
            window?.backgroundColor = .clear
        }
    }
}

/// 浮在玻璃上的层(DESIGN.md 的第 2 层):对话窗口的输入卡片、从它弹出的下拉单(权限档下拉单、命令弹窗),和「回到最新」那一粒。
/// 底也是系统的 Liquid Glass,比窗口的底压得淡得多(浅色不压,深色压一点黑),所以亮一截、艳一截:它取得到同一扇窗口里压在下面的内容
/// (滚过的消息糊着透上来),材质取不到,只取窗口后面的桌面。边、受光与投影都由系统画,这里不描边、不另画投影。
/// 深色下那一点黑是给在前台的窗口的:这时系统把玻璃画得更亮,不压就读不清字。
/// 玻璃要换成不透明的时候(见 `glassIsOpaque`)它也换:撤掉系统玻璃,底与边同 GlassCard,两层靠加重的边分开。
/// 画法只有这一份,外形由用它的两个修饰符给
private struct RaisedGlass<Outline: InsettableShape>: ViewModifier {
    let outline: Outline
    @Environment(\.glassIsOpaque) private var isOpaque

    func body(content: Content) -> some View {
        content
            .background {
                if isOpaque {
                    outline.fill(SurfaceColors.Glass.opaque)
                    outline.strokeBorder(SurfaceColors.Glass.opaqueEdge, lineWidth: 1)
                } else {
                    outline.inset(by: 1).fill(SurfaceColors.Glass.raisedVeil) // 让出边上系统画的那圈光
                }
            }
            // 换样式而不是换一棵视图:开着窗口切换这个设置时,卡里的输入框不重建
            .glassEffect(isOpaque ? .identity : .regular, in: outline)
    }
}

/// 浮在玻璃上的卡(输入卡片、下拉单、审批卡),画法见 `RaisedGlass`。圆角只在这里定:输入卡片与下拉单是同一个模块,圆角一致
public struct RaisedGlassCard: ViewModifier {
    public nonisolated static let radius = DesignTokens.Radius.xl
    public nonisolated static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    public init() {}

    public func body(content: Content) -> some View {
        content.modifier(RaisedGlass(outline: Self.shape))
    }
}

/// 浮在玻璃上的一粒胶囊(「回到最新」),画法见 `RaisedGlass`
public struct RaisedGlassCapsule: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content.modifier(RaisedGlass(outline: Capsule()))
    }
}

extension EnvironmentValues {
    /// 玻璃要不要换成不透明的底:系统开了「降低透明度」或「增强对比度」(系统设置 → 辅助功能 → 显示)
    var glassIsOpaque: Bool {
        accessibilityReduceTransparency || colorSchemeContrast == .increased
    }
}

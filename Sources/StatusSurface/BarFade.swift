import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// 条底下的过渡(DESIGN.md「条底下的过渡」):套在铺到条底下的滚动内容上,内容往上滚进条里时一路变淡、同时糊开。
/// 条(对话窗口的顶栏、设置窗口的标题栏)没有自己的底,也没有线:变淡的是内容自己,没有内容的地方就是窗口原来的玻璃。
///
/// 用法:先套它,再在外面用 `safeAreaInset(edge: .top)` 放条(放在里面条会跟着变淡);窗口的标题栏本来就算在安全区里,只套它就行。
/// 过渡从窗口顶一直铺到条的下沿以下 `tail`,内容停在最上面时从过渡的末尾开始,第一行不会被盖住。
/// 条的下沿以下那一截也算进安全区,滚动视图对安全区里的内容不接点击:正在变淡的那一两行点不到,滚出来就能点。
///
/// 不用系统的滚动边缘过渡(macOS 27.3 实测):它在条的下沿齐齐切断,还画一道 0.5pt 的线。
/// 也不拿玻璃或材质盖上去:它们自己有颜色,没有内容的地方在黑底上会亮出一条灰带
public struct BarFade: ViewModifier {
    /// 过渡伸到条的下沿以下多少
    static let tail = DesignTokens.Spacing.xxl

    /// 内容剩下几成,自上而下:标题那一行的高度上隐约认得出有字,条的下沿处剩一半多,到末尾是完整的。
    /// 按上屏效果调的:糊开会再吃掉一些对比,标题那一行看上去只有一成上下,盖在上面的标题照样清楚
    static let remaining: [(at: CGFloat, opacity: Double)] = [(0, 0), (0.3, 0.26), (0.7, 0.65), (1, 1)]

    public init() {}

    public func body(content: Content) -> some View {
        content
            .background { band { BarBlur() } }
            .mask {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        LinearGradient(stops: Self.remaining.map { .init(color: .black.opacity($0.opacity), location: $0.at) },
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: proxy.safeAreaInsets.top)
                        Color.black
                    }
                    .ignoresSafeArea()
                }
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .safeAreaPadding(.top, Self.tail)
    }

    /// 摆在过渡那一段上:从窗口顶到安全区的下沿
    private func band(@ViewBuilder _ content: @escaping () -> some View) -> some View {
        GeometryReader { proxy in
            content()
                .frame(height: proxy.safeAreaInsets.top)
                .offset(y: -proxy.safeAreaInsets.top)
        }
    }
}

/// 过渡里「糊开」的那一半。自己不画东西,只占着过渡那一段的位置:找到铺在这一段底下的滚动视图,往里面贴一条渐变模糊
private struct BarBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> BarBlurAnchor { BarBlurAnchor() }
    func updateNSView(_ view: BarBlurAnchor, context: Context) { view.needsLayout = true }
    static func dismantleNSView(_ view: BarBlurAnchor, coordinator: ()) { view.detach() }
}

private final class BarBlurAnchor: NSView {
    private var strips: [BarBlurStrip] = []

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 滚动视图可能与它同一拍才建出来,这时还没挂上:下一拍再贴
        DispatchQueue.main.async { [weak self] in self?.attach() }
    }

    override func layout() {
        super.layout()
        attach()
    }

    func detach() {
        strips.forEach { $0.removeFromSuperview() }
        strips = []
    }

    /// 贴上、挪好位置;重复调用结果一样
    private func attach() {
        guard let root = window?.contentView, !bounds.isEmpty else { return detach() }
        let targets = scrollViews(in: root)
        strips.filter { strip in !targets.contains { $0 === strip.superview } }.forEach { $0.removeFromSuperview() }
        strips = targets.map { target in
            let strip = strips.first { $0.superview === target } ?? BarBlurStrip()
            if strip.superview == nil { target.addSubview(strip) }
            strip.frame = target.convert(bounds, from: self).intersection(target.bounds)
            return strip
        }
    }

    /// 铺在这一段底下的滚动视图:把这一段整个铺满的才算。侧栏在旁边;浮在上面的卡片(审批卡、弹窗)长高了会伸进来一截,
    /// 卡里的字不该跟着糊。遇到一个就不再往里找:回复里的代码块自己也是滚动视图
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView {
            return convert(scroll.bounds, from: scroll).contains(bounds.insetBy(dx: 1, dy: 1)) ? [scroll] : []
        }
        return view.subviews.flatMap(scrollViews(in:))
    }
}

/// 贴在滚动视图顶上的一条渐变模糊:最上面最糊,到下沿不糊。滚动时由系统合成,不用重算,与内容有多长无关。
/// 几条限制都是 macOS 27.3 上屏实测的:
/// - 背景滤镜只认父层里已经画好的内容,所以得贴在滚动视图里面,放在旁边不起作用
/// - 不裁进自己的边界,滤镜会作用到整个滚动视图
/// - 滤镜按 1 倍分辨率算,盖到的字会发虚:所以只贴这一条,不挂在整个滚动视图上
/// - 糊开的程度到下沿已经归零,字照样是虚的:条自己也得往下沿渐渐透明,露出底下原来的字,不然下沿是一道横着的硬缝
/// - 遮罩要有限大小,按点取、原点在左上角
private final class BarBlurStrip: NSView {
    /// 最上面糊多开
    private static let radius: Float = 4
    /// 条自己从哪儿起往下渐渐透明(占条高的几成)
    private static let solid: CGFloat = 0.5

    private let edge = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        clipsToBounds = true
        edge.colors = [CGColor.black, CGColor.black, CGColor.clear]
        edge.locations = [0, NSNumber(value: Self.solid), 1]
        edge.startPoint = CGPoint(x: 0.5, y: 0)
        edge.endPoint = CGPoint(x: 0.5, y: 1)
        layer?.mask = edge
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不从 nib 建") }

    /// 与滚动视图同向:遮罩的原点也就在左上角
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        super.setFrameSize(size)
        guard changed else { return }
        backgroundFilters = Self.blur(size: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true) // 窗口拖大小时跟着走,不补动画
        edge.frame = CGRect(origin: .zero, size: size)
        CATransaction.commit()
    }

    private static func blur(size: NSSize) -> [CIFilter] {
        let ramp = CIFilter.linearGradient()
        ramp.point0 = .zero
        ramp.point1 = CGPoint(x: 0, y: size.height)
        ramp.color0 = .white
        ramp.color1 = .black
        let blur = CIFilter.maskedVariableBlur()
        blur.radius = radius
        blur.mask = ramp.outputImage?.cropped(to: CGRect(origin: .zero, size: size))
        return [blur]
    }
}

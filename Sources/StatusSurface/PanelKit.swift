import AppKit
import SwiftUI

/// 面板配置请求(控制器 → 工厂)。测试用假工厂记录并断言这些参数。
struct PanelRequest: Equatable, Sendable {
    /// nonactivating:键盘焦点只留给活跃 app(ADR 来源票 07 的核心红线)
    var styleMask: NSWindow.StyleMask = [.nonactivatingPanel, .borderless]
    var level: NSWindow.Level = .floating // spike 教训:screenSaver 不可取
    var collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    var isOpaque: Bool = false
    var backgroundColorClear: Bool = true
    /// M1 无交互形态:鼠标事件一律穿透
    var ignoresMouseEvents: Bool = true
    /// 锚主屏底部中央的底边距(约 48pt)
    var bottomMargin: CGFloat = 48

    /// 主屏口径(工单 I6):screens 中 origin==zero 者优先,回落 .main。
    static func primaryScreen() -> NSScreen? {
        NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main
    }

    /// 鼠标所在屏的可用区域(会话开场时取;鼠标不在任何屏上则回落主屏)。
    @MainActor
    static func mouseScreenVisibleFrame() -> NSRect? {
        visibleFrame(containing: NSEvent.mouseLocation, among: NSScreen.screens.map { ($0.frame, $0.visibleFrame) })
            ?? primaryScreen()?.visibleFrame
    }

    /// 纯函数:点落在哪块屏的 frame 里,返回那块屏的 visibleFrame(含左/上边缘,不含右/下——相邻两屏交界只归一块)。
    static func visibleFrame(containing point: NSPoint, among screens: [(frame: NSRect, visible: NSRect)]) -> NSRect? {
        screens.first { NSMouseInRect(point, $0.frame, false) }?.visible
    }
}

/// 面板能力面:控制器只依赖此协议;测试注入假面板记录调用。
@MainActor
protocol SurfacePaneling: AnyObject {
    var isVisible: Bool { get }
    /// 呈现:取消进行中的淡出、复位不透明度、置前(绝不 makeKey)
    func show()
    /// 穿透开关(门控放行按钮期间要可点)
    func setIgnoresMouseEvents(_ ignores: Bool)
    func orderOut()
    /// 借键盘:从这一刻起按键进这扇窗,应用不激活,原来的应用仍在最前。只有问卡的输入行用(ADR-0070)
    func borrowKeyboard()
    /// 还键盘:回到借之前接着按键的那扇窗
    func returnKeyboard()
    /// 借着的时候键盘被拿走了(用户点了别处)
    var onKeyboardLost: (@MainActor () -> Void)? { get set }
    /// Core Animation opacity 淡出,完成后回调(已隐藏则立即回调)。
    /// 完成回调可能晚于下一次 show —— 调用方需自行做代际守卫。
    func fadeOut(duration: TimeInterval, then completion: @escaping @MainActor @Sendable () -> Void)
}

/// 面板工厂(注入点):真实现产 NonActivatingPanel,测试产假面板。
@MainActor
protocol PanelMaking: AnyObject {
    func makePanel(request: PanelRequest, contentView: NSView) -> SurfacePaneling
}

/// 绝不夺焦的 NSPanel。已知坑(工单 I6 + spike 教训):
/// NSPanel 的 canBecomeKey 即便 nonactivating + borderless 仍默认 true,
/// 必须子类显式重写返回 false,否则会话期间可能抢走键盘焦点。
/// 唯一的例外是借键盘的那一段(ADR-0070):用户点了问卡的输入行才开,交了、离开了就关。
@MainActor
final class NonActivatingPanel: NSPanel {
    private var isBorrowing = false
    /// 借之前 Vela 自己接着按键的窗(对话窗口开着时);nil = 键盘在别的应用手里
    private weak var lender: NSWindow?
    var onKeyboardLost: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { isBorrowing }
    override var canBecomeMain: Bool { false }

    func borrowKeyboard() {
        lender = NSApp.isActive ? NSApp.keyWindow : nil
        isBorrowing = true
        makeKey()
    }

    func returnKeyboard() {
        guard isBorrowing else { return }
        isBorrowing = false
        guard isKeyWindow else { return }
        if let lender {
            lender.makeKey()
        } else {
            // 键盘在别的应用手里:系统没有「让出键盘」的接口,撤下再放回去,按键就回到最前的那个应用(2026-12-31 真机试过)
            orderOut(nil)
            orderFrontRegardless()
        }
    }

    override func resignKey() {
        super.resignKey()
        guard isBorrowing else { return }
        isBorrowing = false
        onKeyboardLost?()
    }
}

@MainActor
extension NonActivatingPanel: SurfacePaneling {
    func orderOut() { orderOut(nil) } // NSWindow 只有 orderOut(_:);协议收窄为无参

    func show() {
        // 零时长动画包一层,强制终止可能仍在飞行中的淡出动画并复位
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            animator().alphaValue = 1
        }
        orderFrontRegardless() // 只置前,不 makeKey、不激活 app
    }

    func setIgnoresMouseEvents(_ ignores: Bool) {
        ignoresMouseEvents = ignores
    }

    func fadeOut(duration: TimeInterval, then completion: @escaping @MainActor @Sendable () -> Void) {
        guard isVisible else {
            Task { @MainActor in completion() }
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            // 系统开了「减少动态效果」:不加动画,时长归零,直接收起
            ctx.duration = ReducedMotion.duration(duration)
            // 离开屏上的元素加速(DESIGN.md 的缓动意图):曲线写明是缓入,不靠 AppKit 的默认曲线
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: {
            // NSAnimationContext 回调非隔离,跳回 MainActor 再执行
            Task { @MainActor in completion() }
        })
    }
}

/// 真面板工厂:按 request 一次性装配 NonActivatingPanel。
@MainActor
final class RealPanelFactory: PanelMaking {
    func makePanel(request: PanelRequest, contentView: NSView) -> SurfacePaneling {
        let panel = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 64),
            styleMask: request.styleMask,
            backing: .buffered,
            defer: false
        )
        panel.title = "Vela 状态" // 没有标题栏,名字只给读屏与窗口列表
        panel.level = request.level
        panel.collectionBehavior = request.collectionBehavior
        panel.isOpaque = request.isOpaque
        panel.backgroundColor = request.backgroundColorClear ? .clear : .windowBackgroundColor
        panel.hasShadow = false // 阴影由 SwiftUI 玻璃卡自带(卡外留 bleed 出血),避免透明窗口的矩形影子
        panel.ignoresMouseEvents = request.ignoresMouseEvents
        panel.isReleasedWhenClosed = false
        panel.allowsToolTipsWhenApplicationIsInactive = true // Vela 平时不在前台
        panel.hidesOnDeactivate = false // 借过键盘再还回去算一次「应用退到后台」,卡不能跟着藏起来
        panel.contentView = contentView
        panel.orderOut(nil) // 创建即隐藏;呈现时机由 phase 驱动
        return panel
    }
}

/// 浮窗在屏上时定时读指针位置(约 30Hz):窗口不穿透时整块透明出血区都会吃掉点击,
/// 只能按指针在哪儿随时切穿透。不用 mouseMoved 监视:全局监视要辅助功能权限、
/// 拖拽与按键中途收不全。浮窗收起即停。测试注入假件手动走一拍。
@MainActor
protocol PointerPolling: AnyObject {
    /// 开始定时回调(已在运行则不重复装)
    func start(_ tick: @escaping @MainActor () -> Void)
    func stop()
}

/// 真实现:主 runloop 上的 Timer(common 模式,菜单跟踪 / 拖拽时也走);随宿主释放而停
@MainActor
final class LivePointerPoller: PointerPolling {
    static let interval: TimeInterval = 1.0 / 30
    private var timer: Timer?

    func start(_ tick: @escaping @MainActor () -> Void) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        timer.tolerance = Self.interval / 2 // 允许系统合并唤醒,省电;半拍误差看不出
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    isolated deinit {
        timer?.invalidate()
    }
}

/// 内容尺寸变了要通知容器重新吸附窗口:宿主走 frame 布局(见容器注释),
/// SwiftUI 内容变化只会触发宿主自身的 layout(),不会让容器重新布局——
/// 面板一旦以小尺寸建好(比如先出「思考中」),之后的长内容(放行面板的命令 + 按钮)就被裁掉。
final class SelfSizingHostingView<Content: View>: NSHostingView<Content> {
    /// 面板不激活 app、不成 key:不放行首击,第一下点击会被吞掉(放行按钮要点两次)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        // 半点容差:窗口按整点取整,严格不等会每遍布局都判不一致、反复重排
        let size = fittingSize
        if abs(size.width - frame.width) > 0.5 || abs(size.height - frame.height) > 0.5 {
            superview?.needsLayout = true
        }
    }
}

/// 内容容器:宿主 NSHostingView 铺满容器(尺寸=SwiftUI 内容理想尺寸),
/// 每次布局把窗口吸附到「锚定屏(会话开场时鼠标所在屏)底部中央 + bottomMargin」——高度向上生长,
/// 水平居中,实现窗口尺寸自适应字幕(工单 I6)。用户拖过的,吸附到他拖到的地方(见 PanelPlace)。
///
/// 宿主不用约束钉四边:那样 Auto Layout 会按宿主固有尺寸自己改窗口,和这里的 setFrame
/// 两头写窗口尺寸,容器 bounds 与窗口对不上(真机:窗口 52 高、bounds 0 或 236),
/// 内容错位裁切(放行卡换成一句话时,那句话只剩上半截)。窗口尺寸只由这里决定。
@MainActor
final class PanelContentContainerView: NSView {
    /// 锚定屏的可用区域(nil = 主屏)
    var anchorFrame: NSRect?
    var bottomMargin: CGFloat = 48
    /// 用户拖到的地方;nil = 底部中央
    var place: PanelPlace?
    /// 卡外投影的出血:拖动按卡算,不按窗口算
    var bleed = EdgeInsets()
    /// 拖拽图标的位置(宿主坐标)
    var gripRegion: (@MainActor () -> CGRect)?
    /// 可点区域(宿主坐标:左上原点的矩形 + 圆角);nil = 整个容器都可点。
    /// 放行期间窗口不穿透,卡外透明的出血区不该挡住底下应用的点击
    var hitRegion: (@MainActor () -> (rect: CGRect, cornerRadius: CGFloat)?)?
    /// 玻璃卡每次布局摆定就报:卡的屏幕矩形(底左原点)与锚定屏的可用区域。
    /// 指点工具栏靠它把自己摆在卡旁(ADR-0019 决策 2);没上窗口或卡位置还没量到就不报
    var onCardLayout: (@MainActor (_ card: NSRect, _ visible: NSRect) -> Void)?

    /// 装入宿主(frame 布局,不参与约束)
    func embed(_ hosting: NSView) {
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = []
        addSubview(hosting)
        needsLayout = true
    }

    /// 双保险:窗口不穿透时卡外不认点击(真正让点击落到底下应用的是放行期间按指针位置切穿透,见 PointerPolling)
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let region = hitRegion?(), let hosting = subviews.first else { return super.hitTest(point) }
        return Self.card(region).contains(hosting.convert(point, from: superview)) ? super.hitTest(point) : nil
    }

    /// 屏幕坐标的点是否落在玻璃卡里;不知道(还没上窗口、卡片位置没量到)= nil
    func cardContains(screenPoint: NSPoint) -> Bool? {
        guard let window, let region = hitRegion?(), let hosting = subviews.first else { return nil }
        let local = hosting.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        return Self.card(region).contains(local)
    }

    /// 屏幕坐标的点是否落在拖拽图标上
    func gripContains(screenPoint: NSPoint) -> Bool {
        guard let window, let grip = gripRegion?(), let hosting = subviews.first else { return false }
        return grip.contains(hosting.convert(window.convertPoint(fromScreen: screenPoint), from: nil))
    }

    /// 用户把窗口拖到了 `origin`(窗口左下角):记住,卡整张留在屏里
    func drag(to origin: NSPoint) {
        guard let window, let screen = anchorFrame else { return }
        let card = NSRect(origin: NSPoint(x: origin.x + bleed.leading, y: origin.y + bleed.bottom), size: cardSize(window.frame.size))
        place = PanelPlace(card: card, in: screen)
        snapWindow(to: window.frame.size)
        reportCardLayout()
    }

    private func cardSize(_ window: CGSize) -> CGSize {
        CGSize(width: window.width - bleed.leading - bleed.trailing, height: window.height - bleed.top - bleed.bottom)
    }

    /// 玻璃卡的屏幕矩形(AppKit 底左原点,不含投影的出血);没上窗口或卡位置还没量到 = nil。
    /// 卡的区域是宿主坐标(左上原点),从宿主转:它才是那份坐标的主人
    func cardScreenFrame() -> NSRect? {
        guard let window, let hosting = subviews.first,
              let region = hitRegion?(), !region.rect.isEmpty else { return nil }
        return window.convertToScreen(hosting.convert(region.rect, to: nil))
    }

    private static func card(_ region: (rect: CGRect, cornerRadius: CGFloat)) -> NSBezierPath {
        NSBezierPath(roundedRect: region.rect, xRadius: region.cornerRadius, yRadius: region.cornerRadius)
    }

    /// NSView 的布局钩子(注意:NSView 无 viewDidLayout,那是 ViewController 的)
    override func layout() {
        super.layout()
        guard let hosting = subviews.first else { return }
        snapWindow(to: hosting.fittingSize)
        hosting.frame = bounds
        reportCardLayout()
    }

    /// 卡摆定了(这次布局可能动了窗口)就报;量不出卡位置(没上窗口、卡还没量到)或没有屏信息就不报
    private func reportCardLayout() {
        guard let card = cardScreenFrame(),
              let visible = anchorFrame ?? PanelRequest.primaryScreen()?.visibleFrame else { return }
        onCardLayout?(card, visible)
    }

    private func snapWindow(to size: CGSize) {
        guard let window, size.width > 0, size.height > 0 else { return }
        let screen = anchorFrame ?? PanelRequest.primaryScreen()?.visibleFrame
        var origin = window.frame.origin
        if let screen, let place {
            let card = place.origin(of: cardSize(size), in: screen)
            origin = NSPoint(x: card.x - bleed.leading, y: card.y - bleed.bottom)
        } else if let screen {
            origin.x = screen.midX - size.width / 2
            origin.y = screen.minY + bottomMargin // visibleFrame 底(Dock 之上)
        } else {
            origin.y += window.frame.height - size.height // 无屏信息时只贴底,不横移
        }
        let frame = NSRect(origin: origin, size: size)
        guard window.frame != frame else { return }
        window.setFrame(frame, display: false)
    }
}

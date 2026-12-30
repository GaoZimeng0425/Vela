import AppKit
import ScreenContext
import Session

/// 覆盖窗的能力面:`PointingOverlay` 只依赖这个协议,测试注入假窗记录调用(不建真窗盖用户的屏)。
/// 记号 x 的小窗(`PointingMarkerClose.swift`)走同一个面:照抄建窗参数、不穿透、认出元素后挪框
@MainActor
protocol OverlayWindowing: AnyObject {
    var frame: NSRect { get }
    /// 挪到新框(记号 x 的小窗认出元素后跟着挪;不动画)
    func move(to frame: NSRect)
    /// 系统窗口号(窗口清单里 `kCGWindowNumber` 的那个数):登记成「对点击不存在」用
    var overlayWindowID: CGWindowID { get }
    var ignoresMouseEvents: Bool { get set }
    var contentView: NSView? { get set }
    /// 窗口层级(读写;ADR-0057 决定 1):选择器悬停读到菜单级窗口时覆盖窗提到菜单之上,
    /// 落回建窗时的层级。NSWindow 天然满足;测试的假窗记账
    var level: NSWindow.Level { get set }
    /// 呈现:置前但绝不夺焦点
    func show()
    func orderOut()
}

/// 覆盖窗的面板:borderless + nonactivatingPanel。已知坑(NSPanel 即便不激活 app 默认仍可成 key):
/// 不显式关掉,会话期间就可能抢走用户的键盘焦点——ADR-0019 第 2 条的红线
@MainActor
final class PointingOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

extension PointingOverlayPanel: OverlayWindowing {
    var overlayWindowID: CGWindowID { CGWindowID(windowNumber) }

    func move(to frame: NSRect) { setFrame(frame, display: false) }

    func show() { orderFrontRegardless() } // 只置前,不 makeKey、不激活 app

    func orderOut() { orderOut(nil) } // NSWindow 只有带参的 orderOut(_:);协议收窄为无参
}

/// 覆盖窗(ADR-0019 P2 第 2 条):有批在收指向期间每块屏一层、完全透明的窗。没装填指点工具时对鼠标
/// 全穿透——用户照常滚动、点击、切窗口;装填了才接管鼠标、指针变样(点一下是图钉,画一笔是圈选)。
/// 任一批有装填、或屏上还有记号与笔迹时窗留着;全收(`end`)时窗口收走。绝不夺取键盘焦点(从不 makeKey)。
/// 工具栏与装填状态机(`PointingLoader`)在组合方 `PointingSurface`,这里只管盖层、收手势、画笔迹与记号。
/// 全局鼠标监视(ADR-0057 评审必须修:覆盖窗被菜单级窗口压住时收不到 mouseMoved)在 `PointingGlobalMouse.swift`

@MainActor
final class PointingOverlay {
    /// 手势做完才报(Esc、会话结束作废的不报)
    var onGesture: (@MainActor (PointingGesture) -> Void)?
    /// 按下、开始做一个手势
    var onGestureBegan: (@MainActor () -> Void)?
    /// 点了某处记号右上角的 x(ADR-0049 第三轮真机反馈):带记号的归属与序号,转给控制器撤这一处
    var onMarkerRemove: (@MainActor (_ owner: UInt64, _ ordinal: Int) -> Void)?
    /// 选择器悬停的读链口(ADR-0050;组装根注入,去 AXSnapshotter 现读):转给每层的内容视图
    var hoverProbe: (@Sendable (CGPoint) -> ProbedChain?)?

    /// 屏幕清单可注入(测试给假屏;真实现取 `NSScreen.screens`)。`begin` 与每次 `setLoaded` 重新取:
    /// 会话中途插拔显示器,少了的屏收掉窗口,新加的屏补一层
    private let screens: @MainActor () -> [NSScreen]
    private let makeWindow: @MainActor (NSRect) -> any OverlayWindowing
    /// 记号 x 小窗的建窗工厂(仿覆盖窗的 `makeWindow`:测试换假件,不开真窗)
    private let makeCloseWindow: @MainActor (NSRect) -> any OverlayWindowing
    /// 全局鼠标监视(ADR-0057 评审必须修;测试换假件,默认系统)
    private let globalMouseWatching: GlobalMouseWatching
    private var layers: [Layer] = []
    /// 屏上的记号,按序号放、同序号换掉(记号带归属:批收尾按归属清)
    private var markers: [Int: PointingMarker] = [:]
    /// 记号 x 的小窗,按序号一本账(记号二次出现挪框、撤一处/批收尾/全收各关掉对应的)
    private var closeWindows: [Int: any OverlayWindowing] = [:]
    /// 装填着的工具(nil = 全穿透、指针复原)
    private(set) var loadedTool: PointingTool?
    /// 正在收指向的那一批(笔迹归属用):开批时记下,后开的批接手
    private(set) var batchOwner: UInt64 = 0
    /// 正在做手势的那层的视图:手势期间只有它所在的屏不穿透(「仅手势所在屏」)
    private weak var gesturingView: PointingOverlayView?
    /// 有批在收指向才有覆盖窗:`endAll` 之后 `setLoaded` 不把窗口建回来
    private var active = false
    /// 覆盖窗正提在菜单之上(ADR-0057 决定 1):悬停读到菜单级窗口时为 true;
    /// 挪回普通窗口、菜单收起、清悬停、开新批都落回
    private(set) var menuRaised = false
    /// 全局鼠标监视的令牌(nil = 没挂):只活在选择器装填期间
    private var mouseMonitorToken: Any?

    init(
        screens: @escaping @MainActor () -> [NSScreen] = { NSScreen.screens },
        makeWindow: @escaping @MainActor (NSRect) -> any OverlayWindowing = { PointingOverlay.makeWindow(frame: $0) },
        makeCloseWindow: @escaping @MainActor (NSRect) -> any OverlayWindowing = {
            PointingMarkerClose.makeWindow(frame: $0, containing: MarkerCloseButton(frame: .zero))
        },
        globalMouseWatching: GlobalMouseWatching = .live
    ) {
        self.screens = screens
        self.makeWindow = makeWindow
        self.makeCloseWindow = makeCloseWindow
        self.globalMouseWatching = globalMouseWatching
    }

    /// 测试与接线核对现状:现在每层覆盖窗的位置、穿透开关与内容视图。层在屏上 = 在这个清单里
    var layerStates: [(frame: NSRect, ignoresMouseEvents: Bool, view: PointingOverlayView)] {
        layers.map { ($0.window.frame, $0.window.ignoresMouseEvents, $0.view) }
    }

    /// 测试用:现在屏上的记号序号
    var markerOrdinals: [Int] { markers.keys.sorted() }

    /// 测试用:现在开着的记号 x 小窗(按序号,值是摆出来的框)
    var closeWindowFrames: [Int: NSRect] { closeWindows.mapValues(\.frame) }

    // MARK: - 批的生命周期

    /// 开一批:每块屏盖一层,全穿透,什么都不画;屏上的记号与笔迹照现有规则清掉,新的一批从干净开始
    func begin(owner: UInt64) {
        batchOwner = owner
        active = true
        loadedTool = nil
        gesturingView = nil
        markers = [:]
        tearAllDown() // 上一批的层与笔迹全收:新的一批从干净开始
        syncLayers()
        applyGating()
    }

    /// 一批收尾:只清它这一批的记号与笔迹(窗留着——别的批可能还在收、屏上可能还有别的批的残留)。
    /// 全收走走 `end()`
    func end(owner: UInt64) {
        let removed = markers.values.filter { $0.owner == owner }.map(\.ordinal)
        markers = markers.filter { $0.value.owner != owner }
        for ordinal in removed { closeWindows.removeValue(forKey: ordinal)?.orderOut() }
        if !removed.isEmpty { registerClickThrough() } // 收掉的小窗出名单(名单只记现在屏上的)
        for layer in layers {
            layer.view.drop(owner: owner)
            layer.view.replaceMarkers(markers)
        }
    }

    /// 全收(最后一批结束、屏上无残留):窗口收走,笔迹与记号清空,装填回到 nil
    func end() {
        active = false
        loadedTool = nil
        gesturingView = nil
        markers = [:]
        tearAllDown()
        NSCursor.arrow.set()
    }

    /// 装填变了:nil = 所有层全穿透、指针复原;有工具 = 所有层接管鼠标、指针变样。
    /// 顺带重取屏幕清单(会话中途插拔显示器)。装填的不是选择器(或卸了)时,悬停的高亮与卡一并收。
    /// 全局鼠标监视跟着装填走:装填选择器才挂(菜单级窗口压住覆盖窗时 mouseMoved 到不了它,
    /// 悬停靠全局监视喂,ADR-0057 评审必须修),换工具或卸下即拆
    func setLoaded(_ tool: PointingTool?) {
        loadedTool = tool
        if tool == .selector {
            startGlobalMouseFeed()
        } else {
            stopGlobalMouseFeed()
        }
        if tool != .selector {
            for layer in layers { layer.view.clearHover() }
        }
        if tool == nil, gesturingView == nil { NSCursor.arrow.set() } // 在飞的一笔还画着,指针等它做完再复原
        guard active else { return } // 会话外不存在覆盖窗:不建窗、不切穿透
        syncLayers()
        applyGating()
    }

    /// 放上、或换掉这个序号的记号(`target` 先是 nil,认出元素后会被换上有值的);
    /// 顺带摆/挪这一处的 x 小窗(胶囊变宽了小窗跟着挪)
    func show(marker: PointingMarker) {
        markers[marker.ordinal] = marker
        guard active else { return }
        for layer in layers { layer.view.replaceMarkers(markers) }
        placeCloseWindow(for: marker)
    }

    /// 撤掉这个序号的记号与它的笔迹(指向块的 x、记号自己的 x);
    /// 钉住的元素不在这里放(到这件事做完一起放,口径在控制器)
    func remove(_ ordinal: Int) {
        guard let marker = markers.removeValue(forKey: ordinal) else { return }
        closeWindows.removeValue(forKey: ordinal)?.orderOut()
        registerClickThrough() // 收掉的小窗出名单(名单只记现在屏上的)
        for layer in layers {
            layer.view.drop(gesture: marker.gesture)
            layer.view.replaceMarkers(markers)
        }
    }

    /// 作废正在做的手势:之后的松开鼠标不算数,进行中的笔迹清掉;穿透按当前装填恢复
    func cancelGesture() {
        for layer in layers { layer.view.cancelStroke() }
        gesturingView = nil
        applyGating()
        if loadedTool == nil { NSCursor.arrow.set() }
    }

    // MARK: - 内容视图的回调(视图在 makeLayer 里接线)

    /// 视图收到 mouseDown(已换算好按下点、已确认装填着):报告开始,只留手势所在屏不穿透
    func pressDidBegin(in view: PointingOverlayView) {
        gesturingView = view
        onGestureBegan?()
        applyGating()
    }

    /// 视图把一笔做完了(已按按下那一刻的工具判定过):恢复穿透,把手势交出去
    func gestureDidFinish(_ gesture: PointingGesture, in view: PointingOverlayView) {
        guard gesturingView === view else { return } // 不是在做的那笔(end 收走后的迟到的 mouseUp):不报
        gesturingView = nil
        applyGating()
        if loadedTool == nil { NSCursor.arrow.set() } // 画到一半松了工具键:做完这一笔,指针复原
        onGesture?(gesture)
    }

    // MARK: - 层

    @MainActor
    private struct Layer {
        let window: any OverlayWindowing
        let view: PointingOverlayView
        var frame: NSRect { window.frame }
    }

    /// 清单对齐:少了的屏收掉窗口,新加的屏补一层。新层默认穿透,开关由调用方的 applyGating 统一定
    private func syncLayers() {
        let frames = screens().map(\.frame)
        var kept: [Layer] = []
        for layer in layers {
            if frames.contains(layer.frame) {
                kept.append(layer)
            } else {
                layer.window.orderOut()
            }
        }
        layers = kept
        for frame in frames where !layers.contains(where: { $0.frame == frame }) {
            let layer = makeLayer(frame: frame)
            layer.window.show()
            layers.append(layer)
        }
        refrontCloseWindows() // 覆盖窗置前过了:x 小窗再置前一次,别被压住
        applyMenuLevel() // 新建的层在建窗层级:提着层级时插拔显示器,新层也要提到菜单之上(评审建议)
        registerClickThrough()
    }

    private func makeLayer(frame: NSRect) -> Layer {
        let window = makeWindow(frame)
        let view = PointingOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        view.loadedTool = { [weak self] in self?.loadedTool }
        view.primaryHeight = { [weak self] in self?.currentPrimaryHeight() ?? 0 }
        view.pointingOwner = { [weak self] in self?.batchOwner }
        view.hoverProbe = hoverProbe
        view.onMenuRaised = { [weak self] in self?.setMenuRaised($0) }
        view.onPressBegan = { [weak self, weak view] in
            if let self, let view { self.pressDidBegin(in: view) }
        }
        view.onGestureDone = { [weak self, weak view] gesture in
            if let self, let view { self.gestureDidFinish(gesture, in: view) }
        }
        view.replaceMarkers(markers)
        window.contentView = view
        return Layer(window: window, view: view)
    }

    // MARK: - 记号 x 的小窗(ADR-0049 第三轮真机反馈)

    /// 摆/挪这一处记号的 x 小窗:胶囊矩形(主显示器高度把屏幕点换回 AppKit 全局,与覆盖窗画记号同一套换算)
    /// 的右上角居中骑上小窗。记号二次出现(认出元素后胶囊变宽)同窗挪框
    private func placeCloseWindow(for marker: PointingMarker) {
        guard let height = Self.primaryHeight(of: screens()) else { return }
        let anchor = Self.appKitPoint(fromScreen: marker.anchor ?? marker.gesture.anchor, primaryHeight: height)
        let capsule = PointingOverlayView.capsuleRect(for: marker, at: anchor)
        let frame = PointingMarkerClose.frame(onCapsule: capsule)
        let window: any OverlayWindowing
        if let existing = closeWindows[marker.ordinal] {
            window = existing
            window.move(to: frame)
        } else {
            window = makeCloseWindow(frame)
            if let button = window.contentView as? MarkerCloseButton {
                button.label = "移除第 \(marker.ordinal) 处指向"
                button.onRemove = { [weak self] in
                    guard let self, let marker = self.markers[marker.ordinal] else { return } // 已撤的序号不再报
                    self.onMarkerRemove?(marker.owner, marker.ordinal)
                }
            }
            closeWindows[marker.ordinal] = window
        }
        window.show() // 同层级里后置前的在上:小窗压住覆盖窗(胶囊在浮窗级,更高)
        registerClickThrough() // 新小窗进「对点击不存在」的名单(坐标点击的属主查询要越过它)
    }

    /// 覆盖窗每次置前之后,屏上的 x 小窗再置前一次,不然会被刚置前的覆盖窗压住
    private func refrontCloseWindows() {
        for window in closeWindows.values.sorted(by: { $0.overlayWindowID < $1.overlayWindowID }) { window.show() }
    }

    private func tearAllDown() {
        for layer in layers { layer.window.orderOut() }
        layers = []
        for window in closeWindows.values { window.orderOut() }
        closeWindows = [:]
        menuRaised = false // 层重建后都在建窗层级:提层级的状态一并复位
        stopGlobalMouseFeed() // 全收与开新批都走这里:监视只活在意装填期间
        ClickThroughWindows.replace(with: [])
    }

    /// 现在屏上的层与记号 x 小窗登记成「对点击不存在」:干活 Agent 查「这个点上盖着谁家的窗口」时越过它们,
    /// 收音期间在跑的后台任务的坐标点击才不会丢了目标。x 小窗要接真人的点击,但坐标点击是定向投递
    /// (`CGEvent.postToPid`,不经屏幕 hit-test),小窗拦不着;不登记的话,恰好落在这粒 18 点小钮上的
    /// 属主查询会把它当成「Vela 自己的窗口挡着」,属主判成 nil、退回前台目标,点到别的应用头上去。
    /// 装填着也照旧登记——覆盖窗只在人正指点的片刻接管鼠标,平时全穿透
    /// (窗口号 0 = 假窗没有号,不登记)
    private func registerClickThrough() {
        let ids = layers.map(\.window.overlayWindowID) + closeWindows.values.map(\.overlayWindowID)
        ClickThroughWindows.replace(with: Set(ids.filter { $0 != 0 }))
    }

    /// 装填与手势一起定穿透:没装填全穿透;装填了都不穿透;手势进行中只有它所在的屏不穿透,
    /// 其余层暂时改回穿透。画到一半松开工具键(装填变空)也是这样:在飞的一笔照按下那一刻的工具做完,
    /// 做完之前它那一层不能改回穿透(改了这一笔可能收不到松开)。手势做完或作废后,按当前的装填恢复
    private func applyGating() {
        for layer in layers {
            let takesOver: Bool
            if let gesturingView {
                takesOver = layer.view === gesturingView
            } else {
                takesOver = loadedTool != nil
            }
            layer.window.ignoresMouseEvents = !takesOver
        }
    }

    // MARK: - 菜单提层级(ADR-0057 决定 1)

    /// 覆盖窗建窗时的层级:floating − 1(状态浮窗与工具栏之下、普通窗口之上)。
    /// `makeWindow` 与「落回」同一个泉源:落回就是它,不动别人的层级
    static let baseOverlayLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)

    /// 菜单开着时提到的层级:弹出菜单再高一级,主菜单栏也在其下(Loupe 口径)。
    /// 全仓第一次用菜单级:只有覆盖窗本体这几扇,记号 x 小窗不跟着提(被菜单压住是已接受的代价)
    static let menuRaisedLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)

    /// 选择器悬停读到菜单级窗口(true)或挪回普通窗口 / 菜单收起 / 清悬停(false):各层覆盖窗
    /// 提到菜单之上或落回建窗时的层级。幂等(状态没变不重写);开新批重建层后状态复位
    func setMenuRaised(_ raised: Bool) {
        guard raised != menuRaised else { return }
        menuRaised = raised
        applyMenuLevel()
    }

    /// 把当前提/落状态写到每一层(syncLayers 重建层后无条件写一遍:新建的层都在建窗层级,
    /// 提着层级时插拔显示器,新层不能落回建窗层级)
    private func applyMenuLevel() {
        let level = menuRaised ? Self.menuRaisedLevel : Self.baseOverlayLevel
        for layer in layers { layer.window.level = level }
    }

    // MARK: - 全局鼠标监视(ADR-0057 评审必须修)

    /// 挂全局监视(只在意装填着选择器时):菜单级窗口压住覆盖窗时 `mouseMoved` 到不了它,
    /// 悬停的入口在这里。已有令牌不重复装;系统没装上(回 nil)不记令牌,下一次装填再试
    private func startGlobalMouseFeed() {
        guard mouseMonitorToken == nil else { return }
        mouseMonitorToken = globalMouseWatching.install { [weak self] location in
            self?.feedGlobalHover(at: location)
        }
    }

    /// 拆全局监视(换工具、卸装填、开新批、全收各走一次);令牌置 nil,重复拆是空操作
    private func stopGlobalMouseFeed() {
        guard let token = mouseMonitorToken else { return }
        mouseMonitorToken = nil
        globalMouseWatching.remove(token)
    }

    /// 全局监视喂进来的悬停点:先核选择器还装填着,再喂给指针所在屏的视图(全局事件没有
    /// 视图归属)。坐标换算与覆盖窗的 tracking area 路同一泉源,见 `screenPoint(fromGlobalMouseLocation:)`
    private func feedGlobalHover(at location: CGPoint) {
        guard loadedTool == .selector, let height = Self.primaryHeight(of: screens()) else { return }
        let point = Self.screenPoint(fromGlobalMouseLocation: location, primaryHeight: height)
        guard let layer = layers.first(where: { $0.frame.contains(location) }) else { return }
        layer.view.hoverMoved(to: point)
    }

    /// 主显示器整块高度(不是 visibleFrame):AppKit 坐标 ↔ 屏幕点换算的锚
    private func currentPrimaryHeight() -> CGFloat {
        Self.primaryHeight(of: screens()) ?? 0
    }

    // MARK: - 真窗

    /// 真覆盖窗:borderless + nonactivatingPanel 的不夺焦面板。层级取 `.floating` 减一:
    /// 在状态浮窗与工具栏之下、普通窗口之上。默认全穿透,装填了才接管
    static func makeWindow(frame: NSRect) -> any OverlayWindowing {
        let panel = PointingOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Vela 指点" // 没有标题栏,名字只给读屏与窗口列表
        panel.hidesOnDeactivate = false // Vela 平时不在前台,会话期间要一直盖着
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // 全透明层:留着阴影会把整块屏圈出一圈矩形边
        panel.level = baseOverlayLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // NSWindow 默认不分发 mouseMoved:跟踪区开着 .mouseMoved 也收不到(Loupe 同一处显式打开)。
        // 没装填时窗口本来 ignoresMouseEvents,不会因此多收事件;装填着本来就全接管
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        return panel
    }

    // MARK: - 纯函数(测试直接打这些)

    /// AppKit 全局坐标(底左原点)→ 屏幕点(左上原点,与 AX / CGEvent 同系):
    /// `screen.y = 主显示器整块高度 − appkit.y`,`x` 不变。主显示器整块高度取
    /// `frame.origin == .zero` 那块的 `frame.height`(不是 `visibleFrame`)。
    /// 副屏在主屏上方时 AppKit y 是负的,换出来的屏幕点 y 大于主屏高度——这是对的
    static func screenPoint(fromAppKit point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// 全局鼠标监视事件的位置 → 屏幕点(ADR-0057 评审必须修)。`NSEvent.location`(全局监视)
    /// 是「global display coordinates」= AppKit 全局坐标(底左原点、跨屏连续),与覆盖窗的
    /// `mouseMoved` 路终点(`window.convertPoint(toScreen:)` 的产物)同一坐标系,
    /// 换算同一个泉源 `screenPoint(fromAppKit:)`。纯函数,单测直接打
    static func screenPoint(fromGlobalMouseLocation location: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        screenPoint(fromAppKit: location, primaryHeight: primaryHeight)
    }

    /// 反向换算:屏幕点 → AppKit 全局坐标(画记号时把屏幕点换回来)
    static func appKitPoint(fromScreen point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// 手势判定:按**按下那一刻**装填的工具交出手势。图钉钉在按下处(按住拖走也算);
    /// 选择器拖出去超过框选门槛是矩形(松手结算,ADR-0057),不到门槛按「点 + 悬停链上选中的层级」
    /// (`hoverLevel` nil = 悬停没读到链,按没认出兜底);
    /// 圈选交整笔,只点了一下没拖就是只有一个点的圈(首尾自动闭合由消费方处理);
    /// 截图拖出去够远是矩形(往哪边拖都行),只点一下、或拖不到门槛(手抖)按单击——取点下窗口的整窗
    static func gesture(tool: PointingTool, pressedAt: CGPoint, stroke: [CGPoint], hoverLevel: Int? = nil) -> PointingGesture {
        switch tool {
        case .pin: .pin(pressedAt)
        case .selector:
            if isDrag(from: pressedAt, stroke: stroke, threshold: selectorDragThreshold) {
                .selectBox(box: frame(from: pressedAt, to: stroke.last ?? pressedAt), pressedAt: pressedAt)
            } else {
                .select(point: pressedAt, level: hoverLevel)
            }
        case .lasso: .lasso(stroke.isEmpty ? [pressedAt] : stroke)
        case .screenshot:
            if isDrag(from: pressedAt, stroke: stroke) {
                .screenshot(frame(from: pressedAt, to: stroke.last ?? pressedAt))
            } else {
                .screenshotWindow(pressedAt)
            }
        }
    }

    /// 拖出去多远才算「拖了一个框」:不到这个距离按单击处理——手抖不该变成一条细缝
    static let dragThreshold: CGFloat = 12

    /// 选择器的框选门槛(ADR-0057 决定 2,8 点):比截图(12)紧——截图单击有「取点下窗口整窗」兜底,
    /// 门槛可以宽;选择器单击就是钉住,门槛要收得快
    static let selectorDragThreshold: CGFloat = 8

    /// 最后一笔离按下处够远才算拖(门槛由调用方给:截图 12、选择器 8)
    static func isDrag(from pressedAt: CGPoint, stroke: [CGPoint], threshold: CGFloat = dragThreshold) -> Bool {
        guard let last = stroke.last else { return false }
        return hypot(last.x - pressedAt.x, last.y - pressedAt.y) >= threshold
    }

    /// 两个对角点 → 正矩形(往哪边拖都行)
    static func frame(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// 主显示器是哪块、整块多高:`NSScreen.screens` 里 `frame.origin == .zero` 的那块,找不到取 `.main`
    static func primaryHeight(of screens: [NSScreen]) -> CGFloat? {
        (screens.first { $0.frame.origin == .zero } ?? NSScreen.main)?.frame.height
    }
}

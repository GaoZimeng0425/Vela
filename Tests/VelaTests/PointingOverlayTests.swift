import AppKit
import ScreenContext
import Session
import StatusSurface
import Testing
import TestWaits
@testable import Vela

/// 覆盖窗(ADR-0019 P2 第 2 条):坐标换算、手势判定、接管开关、屏幕插拔、会话外不建窗。
/// 全程用假窗与假屏清单——测试进程跑在用户正在用的机器上,不建真窗盖屏。
/// `.serialized`:「对点击不存在的窗口」登记表是进程里共用的一份,几条测试同时开关覆盖窗会互相覆盖
@MainActor
@Suite("PointingOverlay", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct PointingOverlayTests {
    // MARK: - 假件

    /// 假屏:NSScreen 没有公开的构造器,子类只覆写 frame(覆盖窗只读这一项)
    @MainActor
    private final class FakeScreen: NSScreen {
        private let fakeFrame: NSRect
        override var frame: NSRect { fakeFrame }
        init(_ frame: NSRect) {
            self.fakeFrame = frame
            super.init()
        }
    }

    /// 假覆盖窗:记录调用,不建真窗
    @MainActor
    private final class FakeWindow: OverlayWindowing {
        private(set) var frame: NSRect
        /// 假窗的号:从 1000 起一个一个发,登记表的测试要认它们
        let overlayWindowID: CGWindowID
        var ignoresMouseEvents = true
        var contentView: NSView?
        /// 层级记账(ADR-0057:提/落层级直接看这里);建出即建窗层级
        var level = PointingOverlay.baseOverlayLevel
        private(set) var shown = false
        private(set) var out = false
        private static var nextID: CGWindowID = 1000
        init(frame: NSRect) {
            self.frame = frame
            self.overlayWindowID = Self.nextID
            Self.nextID += 1
        }

        func move(to frame: NSRect) { self.frame = frame }
        func show() { shown = true; out = false }
        func orderOut() { out = true }
    }

    /// 屏幕清单的假源:测试中途改 `current` 模拟插拔显示器
    @MainActor
    private final class ScreenList {
        var current: [NSScreen]
        init(_ screens: [NSScreen]) { self.current = screens }
    }

    /// 建窗记录:闭包要逃逸,数组装在类里(嵌套类不继承套件的 @MainActor,显式标上)
    @MainActor
    private final class WindowRecorder {
        private(set) var made: [FakeWindow] = []
        func make(_ frame: NSRect) -> FakeWindow {
            let window = FakeWindow(frame: frame)
            made.append(window)
            return window
        }
    }

    /// 假全局鼠标监视(ADR-0057 评审必须修):记账装/拆次数,留着 handler 供测试喂点;
    /// 测试永不装系统监视(测试进程跑在用户正在用的机器上)
    @MainActor
    private final class FakeMouseWatching {
        /// 调过几次「装」(系统没装上的那次也算调过)
        private(set) var installed = 0
        private(set) var removed = 0
        private(set) var handler: (@MainActor @Sendable (CGPoint) -> Void)?
        private var token: NSObject?
        /// 模拟系统装不上(全局监视回 nil)
        var failsToInstall = false
        var watching: GlobalMouseWatching {
            GlobalMouseWatching(
                install: { [self] handler in
                    installed += 1
                    guard !failsToInstall else { return nil } // 没装上:不留 handler、不记令牌
                    self.handler = handler
                    let token = NSObject()
                    self.token = token
                    return token
                },
                remove: { [self] token in
                    guard let token = token as? NSObject, token === self.token else { return } // 拆错令牌不记(调用方保证不发生)
                    removed += 1
                    self.token = nil
                })
        }

        /// 模拟系统回调(全局坐标,已在主线程)
        func feed(_ location: CGPoint) { handler?(location) }
    }

    /// 主屏(1512×982,origin 零点)+ 副屏(主屏右侧、下沿比主屏低 300)
    private static let primaryFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
    private static let secondaryFrame = NSRect(x: 1512, y: -300, width: 1920, height: 1080)

    private func makeOverlay(_ screenList: ScreenList, _ recorder: WindowRecorder,
                             closeRecorder: WindowRecorder? = nil,
                             watching: FakeMouseWatching = FakeMouseWatching()) -> PointingOverlay {
        let fallback = WindowRecorder()
        return PointingOverlay(
            screens: { screenList.current },
            makeWindow: { recorder.make($0) },
            makeCloseWindow: { (closeRecorder ?? fallback).make($0) },
            globalMouseWatching: watching.watching)
    }

    // MARK: - 真窗属性

    @Test("真覆盖窗开 acceptsMouseMovedEvents(NSWindow 默认不分发 mouseMoved,不开悬停收不到任何移动;ADR-0050)")
    func realWindowAcceptsMouseMoved() {
        let window = PointingOverlay.makeWindow(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let panel = window as? NSPanel
        #expect(panel?.acceptsMouseMovedEvents == true)
        #expect(panel?.canBecomeKey == false) // 不夺键盘焦点的老规矩不破
        window.orderOut() // 从没 show 过,orderOut 只是兜底;isReleasedWhenClosed = false,对象留着随测试结束释放
    }

    // MARK: - 坐标

    @Test("坐标换算:AppKit 底左原点 ↔ 屏幕点左上原点;副屏负 y、主屏高度非整数")
    func coordinates() {
        // 主屏整块高 900:AppKit y=200(底左)是屏幕点 y=700(左上),x 不变
        #expect(PointingOverlay.screenPoint(fromAppKit: CGPoint(x: 100, y: 200), primaryHeight: 900)
            == CGPoint(x: 100, y: 700))
        #expect(PointingOverlay.appKitPoint(fromScreen: CGPoint(x: 100, y: 700), primaryHeight: 900)
            == CGPoint(x: 100, y: 200))
        // 副屏在主屏上方:AppKit y = -100 是屏幕点 y = 1000
        #expect(PointingOverlay.screenPoint(fromAppKit: CGPoint(x: 500, y: -100), primaryHeight: 900)
            == CGPoint(x: 500, y: 1000))
        #expect(PointingOverlay.appKitPoint(fromScreen: CGPoint(x: 500, y: 1000), primaryHeight: 900)
            == CGPoint(x: 500, y: -100))
        // 主屏高度非整数边界
        #expect(PointingOverlay.screenPoint(fromAppKit: CGPoint(x: 10, y: 300.25), primaryHeight: 901.5)
            == CGPoint(x: 10, y: 601.25))
        #expect(PointingOverlay.appKitPoint(fromScreen: CGPoint(x: 10, y: 601.25), primaryHeight: 901.5)
            == CGPoint(x: 10, y: 300.25))
    }

    // MARK: - 手势判定

    @Test("手势判定:图钉按住拖走仍钉在按下处;圈选交整笔;只点一下 = 一个点的圈")
    func gestureJudgment() {
        let pressed = CGPoint(x: 30, y: 40)
        let dragged = [pressed, CGPoint(x: 60, y: 80), CGPoint(x: 90, y: 10)]
        #expect(PointingOverlay.gesture(tool: .pin, pressedAt: pressed, stroke: dragged) == .pin(pressed))
        #expect(PointingOverlay.gesture(tool: .lasso, pressedAt: pressed, stroke: dragged) == .lasso(dragged))
        #expect(PointingOverlay.gesture(tool: .lasso, pressedAt: pressed, stroke: []) == .lasso([pressed]))
    }

    @Test("手势判定(截图):拖出去够远是矩形(往哪边拖都行);只点一下、拖不到门槛 = 点窗口")
    func screenshotGestureJudgment() {
        let pressed = CGPoint(x: 100, y: 100)
        // 往右下拖 100×50:矩形归一到左上角在 (100,100)
        let stroke = [pressed, CGPoint(x: 105, y: 130), CGPoint(x: 200, y: 150)]
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: stroke)
            == .screenshot(CGRect(x: 100, y: 100, width: 100, height: 50)))
        // 往左上拖:对角一样归一
        let backwards = [pressed, CGPoint(x: 40, y: 60)]
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: backwards)
            == .screenshot(CGRect(x: 40, y: 60, width: 60, height: 40)))
        // 拖不到 12pt 门槛(手抖):按单击
        let jiggle = [pressed, CGPoint(x: 104, y: 107)]
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: jiggle)
            == .screenshotWindow(pressed))
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: [])
            == .screenshotWindow(pressed))
    }

    @Test("截图的锚点:拖的框是它的右下角(记号落在框外右下),点窗口是那一点")
    func screenshotAnchor() {
        let rect = CGRect(x: 10, y: 20, width: 300, height: 200)
        #expect(PointingGesture.screenshot(rect).anchor == CGPoint(x: 310, y: 220))
        #expect(PointingGesture.screenshotWindow(CGPoint(x: 5, y: 6)).anchor == CGPoint(x: 5, y: 6))
        #expect(PointingGesture.screenshot(rect).tool == .screenshot)
        #expect(PointingGesture.screenshotWindow(CGPoint(x: 5, y: 6)).tool == .screenshot)
    }

    @Test("截图拖框门槛 = 12pt:拖出去恰好 12pt 算拖框,差一点按点窗口(手抖不该变成细缝)")
    func screenshotDragThreshold() {
        let pressed = CGPoint(x: 100, y: 100)
        #expect(PointingOverlay.isDrag(from: pressed, stroke: [CGPoint(x: pressed.x + 12, y: pressed.y)]))
        #expect(!PointingOverlay.isDrag(from: pressed, stroke: [CGPoint(x: pressed.x + 11.9, y: pressed.y)]))
        // 门槛之上交矩形,之下交「点窗口」
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: [CGPoint(x: pressed.x + 13, y: pressed.y)])
            == .screenshot(CGRect(x: 100, y: 100, width: 13, height: 0)))
        #expect(PointingOverlay.gesture(tool: .screenshot, pressedAt: pressed, stroke: [CGPoint(x: pressed.x + 11.9, y: pressed.y)])
            == .screenshotWindow(pressed))
    }

    // MARK: 选择器的框选手势(ADR-0057 决定 2)

    @Test("选择器手势:拖出超过 8 点算框(往哪边拖都行);恰好 8 点算;差一点仍是点选;门槛与截图的 12 分开")
    func selectorBoxGestureJudgment() {
        let pressed = CGPoint(x: 100, y: 100)
        // 拖出 50×30:矩形归一到左上角,带上按下点(收元素时对它取链)
        #expect(PointingOverlay.gesture(tool: .selector, pressedAt: pressed, stroke: [pressed, CGPoint(x: 150, y: 130)])
            == .selectBox(box: CGRect(x: 100, y: 100, width: 50, height: 30), pressedAt: pressed))
        // 往左上拖:一样归一;按下点不是框的左上角,也带着
        #expect(PointingOverlay.gesture(tool: .selector, pressedAt: pressed, stroke: [pressed, CGPoint(x: 40, y: 60)])
            == .selectBox(box: CGRect(x: 40, y: 60, width: 60, height: 40), pressedAt: pressed))
        // 恰好 8 点算拖框,7.9 不算(单击就是钉,门槛要收得快)
        #expect(PointingOverlay.isDrag(from: pressed, stroke: [CGPoint(x: pressed.x + 8, y: pressed.y)], threshold: 8))
        #expect(PointingOverlay.gesture(tool: .selector, pressedAt: pressed, stroke: [pressed, CGPoint(x: pressed.x + 8, y: pressed.y)])
            == .selectBox(box: CGRect(x: 100, y: 100, width: 8, height: 0), pressedAt: pressed))
        #expect(PointingOverlay.gesture(tool: .selector, pressedAt: pressed, stroke: [pressed, CGPoint(x: pressed.x + 7.9, y: pressed.y)])
            == .select(point: pressed, level: nil))
        // 空笔画:点选
        #expect(PointingOverlay.gesture(tool: .selector, pressedAt: pressed, stroke: []) == .select(point: pressed, level: nil))
        #expect(PointingOverlay.selectorDragThreshold == 8 && PointingOverlay.dragThreshold == 12) // 两个门槛分开
        #expect(PointingGesture.selectBox(box: .zero, pressedAt: .zero).tool == .selector) // 框选归选择器
        // 框选的代表点:框的右下角(记号不盖住框);每处记号另有自己的锚
        #expect(PointingGesture.selectBox(box: CGRect(x: 40, y: 60, width: 60, height: 40), pressedAt: pressed).anchor
            == CGPoint(x: 100, y: 100))
    }

    @Test("笔画采样:离上一个点不到 1pt 的点丢掉;整 1pt 与更远的加")
    func strokeSampling() {
        var stroke: [CGPoint] = []
        stroke = PointingOverlayView.stroke(byAppending: CGPoint(x: 10, y: 10), to: stroke)
        stroke = PointingOverlayView.stroke(byAppending: CGPoint(x: 10.5, y: 10), to: stroke) // 0.5pt:丢
        stroke = PointingOverlayView.stroke(byAppending: CGPoint(x: 10.8, y: 10.1), to: stroke) // <1pt:丢
        #expect(stroke == [CGPoint(x: 10, y: 10)])
        stroke = PointingOverlayView.stroke(byAppending: CGPoint(x: 11, y: 10), to: stroke) // 整 1pt:加
        #expect(stroke == [CGPoint(x: 10, y: 10), CGPoint(x: 11, y: 10)])
    }

    // MARK: - 按住期间滚轮不参与(ADR-0057 决定 2)

    @Test("滚轮按住守卫:没有一笔按着时照常换层级;按下之后滚轮不进(拖框手滑带滚轮不该把悬停层级换掉)")
    func wheelIgnoresWhilePressing() throws {
        let view = PointingOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.loadedTool = { .selector }
        view.primaryHeight = { 600 }
        view.hoverChain = ProbedChain(
            frames: [CGRect(x: 0, y: 0, width: 40, height: 20), CGRect(x: 0, y: 0, width: 500, height: 400),
                     CGRect(x: 0, y: 0, width: 800, height: 600)],
            roles: ["AXButton", "AXWindow", "AXApplication"], labels: ["登录", "登录页", "Safari"],
            defaultIndex: 0, windowFrame: nil, appName: "Safari")
        view.hoverLevel = 0
        /// 滚轮事件(NSEvent 没有滚轮的便捷构造器,经 CGEvent 包):行单位,正 = 向上(1 行 = 1 级),无惯性
        func wheel(lines: Int) -> NSEvent {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                             wheel1: Int32(lines), wheel2: 0, wheel3: 0)!
            return NSEvent(cgEvent: cg)!
        }
        // 对照:没按住时滚轮照常换层级(1 行 = 1 级)
        view.scrollWheel(with: wheel(lines: 1))
        #expect(view.hoverLevel == 1)
        view.hoverLevel = 0
        // 按住期间:滚轮不进,层级不动
        view.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 50, y: 60), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)))
        #expect(view.isPressing)
        view.scrollWheel(with: wheel(lines: 30))
        #expect(view.hoverLevel == 0) // 一点没动
        // 松开之后滚轮恢复参与
        view.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 50, y: 60), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 4, clickCount: 1, pressure: 0)))
        view.scrollWheel(with: wheel(lines: 1))
        #expect(view.hoverLevel == 1)
    }

    // MARK: - 接管开关

    // MARK: - 菜单提层级(ADR-0057 决定 1)

    // MARK: - 全局鼠标监视(ADR-0057 评审必须修:菜单压住覆盖窗时 mouseMoved 到不了它,悬停靠监视喂)

    @Test("全局监视:装填选择器时装恰好一次;换工具、卸装填、全收各拆一次;重复卸装填不重复拆")
    func globalMouseFeedLifecycle() {
        _ = NSApplication.shared
        let watching = FakeMouseWatching()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), WindowRecorder(), watching: watching)
        overlay.begin(owner: 1) // 开新批(tearAllDown):没装过,空拆
        #expect(watching.installed == 0 && watching.removed == 0)

        overlay.setLoaded(.selector)
        #expect(watching.installed == 1 && watching.removed == 0) // 装了恰好一次
        overlay.setLoaded(.selector) // 同工具再 setLoaded:不重复装(令牌已挂)
        #expect(watching.installed == 1)

        overlay.setLoaded(.lasso) // 换成别的工具:拆
        #expect(watching.installed == 1 && watching.removed == 1)
        overlay.setLoaded(.selector) // 再装填:再装一次
        #expect(watching.installed == 2 && watching.removed == 1)

        overlay.end() // 全收:拆
        #expect(watching.installed == 2 && watching.removed == 2)

        overlay.begin(owner: 2) // 新批再装填
        overlay.setLoaded(.selector)
        #expect(watching.installed == 3 && watching.removed == 2)
        overlay.setLoaded(nil) // 卸装填:拆
        #expect(watching.removed == 3)
        overlay.setLoaded(nil) // 重复卸装填:不重复拆(令牌已置 nil)
        #expect(watching.installed == 3 && watching.removed == 3)
        overlay.end()
    }

    @Test("经喂入口的提/落:菜单上的点喂进来,读回菜单链各层到 102;挪回普通窗口落回 floating−1;没装填的回调直接丢")
    func globalMouseFeedRaisesMenuLevel() async throws {
        _ = NSApplication.shared
        let watching = FakeMouseWatching()
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), recorder, watching: watching)
        let menuChain = ProbedChain(
            frames: [CGRect(x: 10, y: 300, width: 120, height: 22), CGRect(x: 0, y: 0, width: 800, height: 600)],
            roles: ["AXMenuItem", "AXMenu"], labels: ["拷贝", "编辑"],
            defaultIndex: 0, windowFrame: nil, appName: "备忘录", topmostIsMenu: true)
        let normalChain = ProbedChain(
            frames: [CGRect(x: 10, y: 300, width: 40, height: 20), CGRect(x: 0, y: 0, width: 800, height: 600)],
            roles: ["AXButton", "AXWindow"], labels: ["登录", "登录页"],
            defaultIndex: 0, windowFrame: nil, appName: "备忘录")
        overlay.begin(owner: 1)
        overlay.setLoaded(.selector)
        #expect(watching.installed == 1)
        // 读链口直接接在视图上(makeLayer 的接线同款;换 overlay.hoverProbe 不会更新已建的视图)
        let view = try #require(overlay.layerStates.first?.view)
        view.hoverProbe = { _ in menuChain }
        // 喂一个菜单上的点(AppKit 全局坐标,主屏内):读回菜单链 → 各层提到 102
        watching.feed(CGPoint(x: 100, y: 700))
        await TestWaits.untilOnMain { recorder.made.allSatisfy { $0.level == PointingOverlay.menuRaisedLevel } }
        // 挪回普通窗口:读链口换成普通链,喂同一点 → 落回建窗层级
        view.hoverProbe = { _ in normalChain }
        watching.feed(CGPoint(x: 120, y: 700))
        await TestWaits.untilOnMain { recorder.made.allSatisfy { $0.level == PointingOverlay.baseOverlayLevel } }
        // 卸装填后喂:直接丢(不读链、不提层级)
        overlay.setLoaded(nil)
        view.hoverProbe = { _ in menuChain }
        watching.feed(CGPoint(x: 130, y: 700))
        try? await Task.sleep(for: .milliseconds(50)) // 给可能乱飞的结果一点时间(上限 50ms)
        #expect(!overlay.menuRaised && recorder.made.allSatisfy { $0.level == PointingOverlay.baseOverlayLevel })
        overlay.end()
    }

    @Test("全局监视的坐标换算(纯函数):主屏一例、副屏排在主屏左侧一例(x 为负);与 AppKit 路同一泉源")
    func globalMouseLocationConversion() {
        // 主屏整块高 982:AppKit (100, 700) → 屏幕点 (100, 282)
        #expect(PointingOverlay.screenPoint(fromGlobalMouseLocation: CGPoint(x: 100, y: 700), primaryHeight: 982)
            == CGPoint(x: 100, y: 282))
        // 副屏排在主屏左侧:AppKit x 为负,屏幕点 x 同值(左上原点系里左侧屏 x 为负,合法)
        #expect(PointingOverlay.screenPoint(fromGlobalMouseLocation: CGPoint(x: -500, y: 200), primaryHeight: 982)
            == CGPoint(x: -500, y: 782))
        // 与覆盖窗 tracking area 路的终点同一泉源(不是另一套换算)
        #expect(PointingOverlay.screenPoint(fromGlobalMouseLocation: CGPoint(x: 10, y: 20), primaryHeight: 90)
            == PointingOverlay.screenPoint(fromAppKit: CGPoint(x: 10, y: 20), primaryHeight: 90))
    }

    @Test("系统装不上监视(回 nil):不记令牌,卸装填不空拆;下一次装填选择器再试,装上了才有得拆")
    func globalMouseFeedRetriesWhenInstallFails() {
        _ = NSApplication.shared
        let watching = FakeMouseWatching()
        watching.failsToInstall = true
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), WindowRecorder(), watching: watching)
        overlay.begin(owner: 1)
        overlay.setLoaded(.selector) // 调了「装」,系统没装上
        #expect(watching.installed == 1 && watching.removed == 0)
        overlay.setLoaded(nil) // 没有令牌:拆是空操作
        #expect(watching.removed == 0)
        watching.failsToInstall = false
        overlay.setLoaded(.selector) // 再装填:再试一次,这次装上
        #expect(watching.installed == 2)
        overlay.setLoaded(nil)
        #expect(watching.removed == 1) // 装上的那次拆了
        overlay.end()
    }

    @Test("菜单提层级:悬停读到菜单 → 各层提到弹出菜单之上;落回必须是建窗时的层级(不动别人的层级);幂等")
    func menuLevelRaiseAndDrop() throws {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame), FakeScreen(Self.secondaryFrame)]), recorder)
        overlay.begin(owner: 1)
        overlay.setLoaded(.selector)
        let base = PointingOverlay.baseOverlayLevel
        #expect(recorder.made.allSatisfy { $0.level == base })
        // 提:各层到弹出菜单(101)再高一级;主菜单栏 24 也在其下
        overlay.setMenuRaised(true)
        #expect(overlay.menuRaised)
        #expect(recorder.made.allSatisfy { $0.level == PointingOverlay.menuRaisedLevel })
        #expect(PointingOverlay.menuRaisedLevel.rawValue == 102)
        // 落:回到建窗时的层级(floating − 1),不是随便一个别的层级
        overlay.setMenuRaised(false)
        #expect(!overlay.menuRaised)
        #expect(recorder.made.allSatisfy { $0.level == base })
        // 幂等:重复同向不重写(状态没变)
        overlay.setMenuRaised(true)
        overlay.setMenuRaised(true)
        #expect(recorder.made.allSatisfy { $0.level == PointingOverlay.menuRaisedLevel })
        overlay.setMenuRaised(false)
        overlay.setMenuRaised(false)
        #expect(recorder.made.allSatisfy { $0.level == base })
        overlay.end()
    }

    @Test("开新批重建层后提层级状态复位:上一批提着的层级不带进新批(新层都在建窗层级,落回无空写)")
    func menuRaisedResetsOnNewBatch() throws {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), recorder)
        overlay.begin(owner: 1)
        overlay.setMenuRaised(true)
        #expect(overlay.menuRaised && recorder.made.allSatisfy { $0.level == PointingOverlay.menuRaisedLevel })
        // 全收再开:层是新建的(建窗层级),状态复位(旧层还留在 made 的历史里,看最新建的)
        overlay.end()
        overlay.begin(owner: 2)
        #expect(!overlay.menuRaised)
        #expect(recorder.made.last?.level == PointingOverlay.baseOverlayLevel)
        // 先落回(状态已复位,幂等不空写)、再提,仍有效
        overlay.setMenuRaised(false)
        #expect(!overlay.menuRaised)
        overlay.setMenuRaised(true)
        #expect(recorder.made.last?.level == PointingOverlay.menuRaisedLevel)
        overlay.end()
    }

    @Test("真覆盖窗的层级常量:建窗即 floating − 1,菜单级是弹出菜单(101)再高一级(全仓第一次用菜单级)")
    func realWindowLevelConstants() throws {
        #expect(PointingOverlay.baseOverlayLevel.rawValue == NSWindow.Level.floating.rawValue - 1)
        #expect(PointingOverlay.menuRaisedLevel.rawValue == 101 + 1)
        let panel = try #require(PointingOverlay.makeWindow(frame: Self.primaryFrame) as? NSPanel)
        #expect(panel.level == PointingOverlay.baseOverlayLevel) // makeWindow 与落回同一泉源
        panel.orderOut(nil) // 从没 show 过,orderOut 只是兜底(NSPanel 的带参形式)
    }

    @Test("接管开关:begin 每屏一层全穿透;装填才接管、卸下复原;end 全收走")
    func gating() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame), FakeScreen(Self.secondaryFrame)]), recorder)

        overlay.begin(owner: 1)
        #expect(overlay.layerStates.count == 2 && recorder.made.count == 2)
        #expect(overlay.layerStates.allSatisfy { $0.ignoresMouseEvents }) // 全穿透
        #expect(recorder.made.allSatisfy { $0.shown })

        overlay.setLoaded(.pin)
        #expect(overlay.layerStates.count == 2 && overlay.layerStates.allSatisfy { !$0.ignoresMouseEvents })

        overlay.setLoaded(nil)
        #expect(overlay.layerStates.allSatisfy { $0.ignoresMouseEvents })

        overlay.setLoaded(.lasso)
        #expect(overlay.layerStates.allSatisfy { !$0.ignoresMouseEvents })

        overlay.end()
        #expect(overlay.layerStates.isEmpty)
        #expect(recorder.made.count == 2 && recorder.made.allSatisfy { $0.out })
        #expect(overlay.markerOrdinals.isEmpty)
    }

    @Test("仅手势所在屏:按下之后其余层暂时穿透,做完 / 作废后按当前装填恢复")
    func gestureGatesOnlyItsScreen() throws {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame), FakeScreen(Self.secondaryFrame)]), recorder)
        var began = 0
        var reported: [PointingGesture] = []
        overlay.onGestureBegan = { began += 1 }
        overlay.onGesture = { reported.append($0) }

        overlay.begin(owner: 1)
        overlay.setLoaded(.pin)
        let view = try #require(overlay.layerStates.first { $0.frame == Self.secondaryFrame }?.view)

        overlay.pressDidBegin(in: view)
        #expect(began == 1)
        #expect(overlay.layerStates.allSatisfy { $0.view === view ? !$0.ignoresMouseEvents : $0.ignoresMouseEvents })

        overlay.gestureDidFinish(.pin(CGPoint(x: 100, y: 100)), in: view)
        #expect(reported == [.pin(CGPoint(x: 100, y: 100))])
        #expect(overlay.layerStates.allSatisfy { !$0.ignoresMouseEvents }) // 还装填着:都恢复接管

        overlay.pressDidBegin(in: view)
        overlay.cancelGesture()
        #expect(began == 2 && reported.count == 1) // 作废的不报
        #expect(overlay.layerStates.allSatisfy { !$0.ignoresMouseEvents })
    }

    @Test("画到一半装填变空(松开工具键):这一笔所在的屏照旧接管,做完才全穿透、这一笔照报")
    func gestureSurvivesUnload() throws {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame), FakeScreen(Self.secondaryFrame)]), recorder)
        var reported: [PointingGesture] = []
        overlay.onGesture = { reported.append($0) }

        overlay.begin(owner: 1)
        overlay.setLoaded(.lasso)
        let view = try #require(overlay.layerStates.first { $0.frame == Self.primaryFrame }?.view)
        overlay.pressDidBegin(in: view)
        overlay.setLoaded(nil) // 画到一半松开工具键
        #expect(overlay.layerStates.map(\.ignoresMouseEvents) == [false, true]) // 这一笔还在:主屏照旧接管,副屏穿透

        overlay.gestureDidFinish(.lasso([CGPoint(x: 1, y: 1)]), in: view)
        #expect(reported == [.lasso([CGPoint(x: 1, y: 1)])])
        #expect(overlay.layerStates.allSatisfy { $0.ignoresMouseEvents }) // 做完了:没装填,全穿透

        overlay.end()
    }

    @Test("插拔显示器:begin 与每次 setLoaded 重取清单,少了的收掉、新加的补上")
    func screenPlugUnplug() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let primary = FakeScreen(Self.primaryFrame)
        let secondary = FakeScreen(Self.secondaryFrame)
        let screenList = ScreenList([primary])
        let overlay = makeOverlay(screenList, recorder)

        overlay.begin(owner: 1)
        #expect(overlay.layerStates.count == 1)

        screenList.current = [primary, secondary]
        overlay.setLoaded(.pin) // 装填顺带重取:副屏补一层
        #expect(overlay.layerStates.count == 2)
        #expect(overlay.layerStates.allSatisfy { !$0.ignoresMouseEvents })

        screenList.current = [secondary]
        overlay.setLoaded(.pin) // 主屏拔了:它的层收掉
        #expect(overlay.layerStates.count == 1 && overlay.layerStates.first?.frame == Self.secondaryFrame)
        let primaryWindow = recorder.made.first { $0.frame == Self.primaryFrame }
        #expect(primaryWindow?.out == true)
    }

    @Test("对点击不存在:屏上的层登记进「这个点上盖着谁」的查询,装填着也照旧;end 清空")
    func registersClickThrough() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame), FakeScreen(Self.secondaryFrame)]), recorder)

        overlay.begin(owner: 1)
        let ids = Set(recorder.made.map(\.overlayWindowID))
        #expect(ids.count == 2 && ClickThroughWindows.current == ids)

        overlay.setLoaded(.pin)
        #expect(ClickThroughWindows.current == ids)

        overlay.end()
        #expect(ClickThroughWindows.current.isEmpty)
    }

    @Test("end 之后 setLoaded / show / cancelGesture 都不把窗口建回来;再 begin 才有")
    func afterEndStaysDown() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), recorder)

        overlay.begin(owner: 1)
        overlay.setLoaded(.pin)
        #expect(overlay.layerStates.count == 1)
        overlay.end()
        #expect(recorder.made.count == 1 && recorder.made[0].out)

        overlay.setLoaded(.lasso)
        #expect(overlay.layerStates.isEmpty && recorder.made.count == 1) // 没建新的
        overlay.show(marker: PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 5, y: 5)), target: nil))
        #expect(overlay.layerStates.isEmpty && recorder.made.count == 1)
        overlay.cancelGesture()
        #expect(overlay.layerStates.isEmpty && recorder.made.count == 1)

        overlay.begin(owner: 1)
        #expect(overlay.layerStates.count == 1 && recorder.made.count == 2)
        #expect(overlay.markerOrdinals.isEmpty) // 新的一场不带上一场的记号
    }

    @Test("记号:同一序号再 show 是换掉,不是新增;end 清空")
    func markerReplace() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([]), recorder)
        overlay.begin(owner: 1)
        #expect(overlay.layerStates.isEmpty) // 没有屏就没有层,记号照样记账

        overlay.show(marker: PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 10, y: 10)), target: nil))
        #expect(overlay.markerOrdinals == [1])
        overlay.show(marker: PointingMarker(
            owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 10, y: 10)),
            target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "计算器")))
        #expect(overlay.markerOrdinals == [1]) // 还是只有一处
        overlay.show(marker: PointingMarker(owner: 1, ordinal: 2, gesture: .lasso([CGPoint(x: 1, y: 1)]), target: nil))
        #expect(overlay.markerOrdinals == [1, 2])

        overlay.end()
        #expect(overlay.markerOrdinals.isEmpty)
    }

    // MARK: - 批归属(ADR-0019:记号与笔迹带 owner,批收尾只清自己的)

    @Test("记号带归属:end(owner:) 只清这一批的记号,别的批的留着;全收(end)才清屏")
    func markersClearedPerOwner() {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([]), recorder)
        overlay.begin(owner: 1)
        overlay.show(marker: PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 10, y: 10)), target: nil))
        overlay.show(marker: PointingMarker(owner: 2, ordinal: 2, gesture: .lasso([CGPoint(x: 1, y: 1)]), target: nil))
        #expect(overlay.markerOrdinals == [1, 2])

        overlay.end(owner: 1)
        #expect(overlay.markerOrdinals == [2]) // 批 2 的记号留着

        overlay.end(owner: 2)
        #expect(overlay.markerOrdinals.isEmpty)
        overlay.end() // 全收:窗口与记账清空
        #expect(overlay.markerOrdinals.isEmpty && overlay.layerStates.isEmpty)
    }

    @Test("笔迹带归属:画完的圈记下当时那一批;end(owner:) 清它的圈,别的批的留着")
    func inkClearedPerOwner() throws {
        _ = NSApplication.shared
        let recorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), recorder)
        overlay.begin(owner: 7)
        let view = try #require(overlay.layerStates.first?.view)
        view.loadedTool = { .lasso }
        view.primaryHeight = { 1000 }
        func click(_ point: NSPoint, number: Int) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: number, clickCount: 1, pressure: 1))
        }
        // 批 7 画一圈(单点圈也留轮廓)
        view.mouseDown(with: try click(NSPoint(x: 50, y: 60), number: 1))
        view.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 50, y: 60), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)))
        #expect(view.inkOwners == [7]) // 归属记的是开批时的批号
        // 批 8 接手(begin 换当前批),再画一圈
        overlay.begin(owner: 8)
        let nextView = try #require(overlay.layerStates.first?.view)
        nextView.loadedTool = { .screenshot }
        nextView.primaryHeight = { 1000 }
        nextView.mouseDown(with: try click(NSPoint(x: 10, y: 10), number: 3))
        nextView.mouseDragged(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 110, y: 110), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 4, clickCount: 1, pressure: 1))) // 拖出去才算截图的框
        nextView.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 110, y: 110), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 5, clickCount: 1, pressure: 0)))
        #expect(nextView.inkOwners == [8]) // begin 清过上一批的层:只剩这一笔
        #expect(overlay.markerOrdinals.isEmpty) // 开新批清屏上的记号(现有语义)
        // 批 8 收:它的笔迹清掉(窗还留着);再开一批批 9 画圈,批 8 的 end 碰不到它
        overlay.end(owner: 8)
        #expect(nextView.inkOwners.isEmpty && overlay.layerStates.count == 1)
        overlay.begin(owner: 9)
        let last = try #require(overlay.layerStates.first?.view)
        last.loadedTool = { .lasso }
        last.primaryHeight = { 1000 }
        last.mouseDown(with: try click(NSPoint(x: 20, y: 20), number: 5))
        last.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 6, clickCount: 1, pressure: 0)))
        #expect(last.inkOwners == [9])
        overlay.end(owner: 8) // 别的批收尾:批 9 的圈还在
        #expect(last.inkOwners == [9])
        overlay.end(owner: 9)
        #expect(last.inkOwners.isEmpty)
        overlay.end()
    }

    // MARK: - 真窗参数(建出来不显示,不盖屏)

    @Test("真覆盖窗:不夺焦面板、层级在 .floating 之下、默认穿透、全透明无影")
    func realWindowBasics() throws {
        _ = NSApplication.shared
        let panel = try #require(PointingOverlay.makeWindow(frame: Self.primaryFrame) as? NSPanel)
        #expect(panel.styleMask == [.borderless, .nonactivatingPanel])
        #expect(panel.accessibilityTitle() == "Vela 指点") // 没有标题栏,名字只给读屏与窗口列表
        #expect(panel.canBecomeKey == false && panel.canBecomeMain == false)
        #expect(panel.level.rawValue == NSWindow.Level.floating.rawValue - 1)
        #expect(panel.isOpaque == false && panel.backgroundColor == .clear)
        #expect(panel.hasShadow == false)
        #expect(panel.ignoresMouseEvents == true)
        #expect(panel.hidesOnDeactivate == false)
        #expect(panel.isReleasedWhenClosed == false)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))
        #expect(panel.frame == Self.primaryFrame)
        #expect(panel.isVisible == false) // 从不 orderFront:测试不往用户屏上盖窗
    }

    @Test("鼠标事件的位置经真窗口换算(建窗不显示):窗口里的点 → AppKit 全局 → 屏幕点,报出去的图钉落在按下处")
    func eventLocationThroughRealWindow() throws {
        _ = NSApplication.shared
        // 窗口摆在 AppKit (300, 100) 起、800×600;主屏整块高 1000
        let frame = NSRect(x: 300, y: 100, width: 800, height: 600)
        let panel = try #require(PointingOverlay.makeWindow(frame: frame) as? NSPanel)
        let view = PointingOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = view
        view.loadedTool = { .pin }
        view.primaryHeight = { 1000 }
        var reported: PointingGesture?
        view.onGestureDone = { reported = $0 }

        // 窗口里的点 (50, 500):AppKit 全局 (350, 600) → 屏幕点 (350, 400)
        let location = NSPoint(x: 50, y: 500)
        let number = Int(panel.windowNumber)
        view.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0, windowNumber: number,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        view.mouseUp(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0, windowNumber: number,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 0)))
        #expect(reported == .pin(CGPoint(x: 350, y: 400)))
        #expect(panel.isVisible == false)
    }

    // MARK: - 记号右上角的 x(ADR-0049 第三轮真机反馈)

    private let 删除 = PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")

    @Test("胶囊矩形(纯函数):三件工具都放在代表点右下方 8pt、不盖住指的东西;认出元素后胶囊变宽")
    func capsuleRectForTools() {
        let pin = PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 100, y: 200)), target: nil)
        let lasso = PointingMarker(owner: 1, ordinal: 2,
                                   gesture: .lasso([CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0), CGPoint(x: 200, y: 100), CGPoint(x: 0, y: 100)]),
                                   target: nil) // 圈选只取图,胶囊上只有序号
        let shot = PointingMarker(owner: 1, ordinal: 3, gesture: .screenshot(CGRect(x: 0, y: 0, width: 200, height: 100)), target: nil)
        for marker in [pin, lasso, shot] {
            let anchor = marker.gesture.anchor // 图钉是那一点、圈选是重心 (100,50)、截图是右下角 (200,100)
            let rect = PointingOverlayView.capsuleRect(for: marker, at: anchor)
            #expect(rect.minX == anchor.x + DesignTokens.Spacing.sm)
            #expect(rect.maxY == anchor.y - DesignTokens.Spacing.sm) // 底沿在代表点下方之外,隔 8pt
            #expect(rect.width > 0 && rect.height > 0)
        }
        // 认出元素后加「角色「标签」」:同一锚点胶囊变宽、高不变
        let named = PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 100, y: 200)), target: 删除)
        let plain = PointingOverlayView.capsuleRect(for: pin, at: NSPoint(x: 100, y: 200))
        let wide = PointingOverlayView.capsuleRect(for: named, at: NSPoint(x: 100, y: 200))
        #expect(wide.width > plain.width && wide.height == plain.height)
    }

    @Test("x 小窗的框(纯函数):居中骑在胶囊矩形的右上角上")
    func closeFrameRidesTopRight() {
        #expect(PointingMarkerClose.frame(onCapsule: NSRect(x: 100, y: 100, width: 40, height: 20))
            == NSRect(x: 100 + 40 - 9, y: 100 + 20 - 9, width: 18, height: 18))
    }

    @Test("x 小窗:show 建、帧骑在胶囊右上角;认出元素后帧跟着挪;remove / end(owner:) / begin 关掉对应的;进出「对点击不存在」的名单")
    func markerCloseWindowLifecycle() throws {
        let recorder = WindowRecorder()
        let closeRecorder = WindowRecorder()
        let overlay = makeOverlay(ScreenList([FakeScreen(Self.primaryFrame)]), recorder, closeRecorder: closeRecorder)
        overlay.begin(owner: 1)
        let marker = PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 100, y: 200)), target: nil)
        overlay.show(marker: marker)
        #expect(overlay.closeWindowFrames.count == 1 && closeRecorder.made.count == 1)
        // 帧居中骑在胶囊右上角(屏幕点 → AppKit 全局,与覆盖窗画记号同一套换算;主屏整块高 982)
        let anchor = PointingOverlay.appKitPoint(fromScreen: CGPoint(x: 100, y: 200), primaryHeight: 982)
        let capsule = PointingOverlayView.capsuleRect(for: marker, at: anchor)
        #expect(closeRecorder.made[0].frame == PointingMarkerClose.frame(onCapsule: capsule))
        // 认出元素后胶囊变宽:同一扇小窗挪到新的右上角,不建新窗
        let named = PointingMarker(owner: 1, ordinal: 1, gesture: .pin(CGPoint(x: 100, y: 200)), target: 删除)
        overlay.show(marker: named)
        #expect(closeRecorder.made.count == 1)
        #expect(closeRecorder.made[0].frame == PointingMarkerClose.frame(onCapsule: PointingOverlayView.capsuleRect(for: named, at: anchor)))
        // 记号 x 小窗与覆盖层一起登记成「对点击不存在」(坐标点击的属主查询要越过它)
        #expect(ClickThroughWindows.current
            == Set(recorder.made.map(\.overlayWindowID)).union([closeRecorder.made[0].overlayWindowID]))
        // 装填变化重排层(覆盖窗再置前):x 小窗跟着再置前,不被压住;名单照旧(层与 x 小窗都在)
        overlay.setLoaded(.pin)
        #expect(closeRecorder.made[0].shown && !closeRecorder.made[0].out)
        #expect(ClickThroughWindows.current
            == Set(recorder.made.map(\.overlayWindowID)).union([closeRecorder.made[0].overlayWindowID]))
        // 撤一处:小窗关掉,名单收回只剩覆盖层
        overlay.remove(1)
        #expect(overlay.closeWindowFrames.isEmpty && closeRecorder.made[0].out)
        #expect(ClickThroughWindows.current == Set(recorder.made.map(\.overlayWindowID)))
        // 按归属收:只关那一批的(再 show 的序号 1 新建了一扇小窗,序号 2 又一扇);序号 1 的小窗出名单
        overlay.show(marker: marker)
        overlay.show(marker: PointingMarker(owner: 2, ordinal: 2, gesture: .pin(CGPoint(x: 10, y: 10)), target: nil))
        overlay.end(owner: 1)
        #expect(overlay.closeWindowFrames.count == 1)
        #expect(closeRecorder.made[1].out && !closeRecorder.made[2].out)
        #expect(ClickThroughWindows.current
            == Set(recorder.made.map(\.overlayWindowID)).union([closeRecorder.made[2].overlayWindowID]))
        // 开新批:全关(begin 清屏),名单只剩重排后还在屏上的那一层(旧层已收走,不在名单)
        overlay.begin(owner: 3)
        #expect(overlay.closeWindowFrames.isEmpty && closeRecorder.made.allSatisfy(\.out))
        #expect(ClickThroughWindows.current == [recorder.made.last!.overlayWindowID])
        overlay.end()
    }

    @Test("x 钮:钮内松开才报移除,拖出去松开不算;读屏是按钮「移除第 N 处指向」")
    func markerCloseButtonClick() throws {
        let button = MarkerCloseButton(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        button.label = "移除第 3 处指向"
        var removed = 0
        button.onRemove = { removed += 1 }
        func up(at point: NSPoint, number: Int) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: number, clickCount: 1, pressure: 0))
        }
        button.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 9, y: 9), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        button.mouseUp(with: try up(at: NSPoint(x: 9, y: 9), number: 1))
        #expect(removed == 1) // 圆心:在钮内
        button.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 9, y: 9), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)))
        button.mouseUp(with: try up(at: NSPoint(x: 18, y: 18), number: 3))
        #expect(removed == 1) // 拖出圆外松开:不算
        #expect(button.isAccessibilityElement() && button.accessibilityLabel() == "移除第 3 处指向")
        #expect(button.accessibilityRole() == .button)
    }

    @Test("真 x 小窗:与覆盖窗同款面板,唯一的实质差别是不穿透(要接点击);默认不上屏")
    func realCloseWindowBasics() throws {
        _ = NSApplication.shared
        let button = MarkerCloseButton(frame: .zero)
        let panel = try #require(PointingMarkerClose.makeWindow(
            frame: NSRect(x: 0, y: 0, width: 18, height: 18), containing: button) as? NSPanel)
        #expect(panel.styleMask == [.borderless, .nonactivatingPanel])
        #expect(panel.canBecomeKey == false && panel.canBecomeMain == false) // 绝不夺键盘焦点
        #expect(panel.level.rawValue == NSWindow.Level.floating.rawValue - 1) // 与覆盖窗同层,压在它上面靠置前次序
        #expect(panel.ignoresMouseEvents == false)
        #expect(panel.isOpaque == false && panel.backgroundColor == .clear && panel.hasShadow == false)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(button.frame.size == NSSize(width: 18, height: 18)) // 钮铺满小窗
        #expect(panel.isVisible == false) // 从不 orderFront:测试不往用户屏上盖窗
    }
}

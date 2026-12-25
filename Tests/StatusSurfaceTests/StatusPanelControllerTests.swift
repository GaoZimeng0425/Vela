import AppKit
import Testing
@testable import StatusSurface

// MARK: - 假时钟

/// 假时钟:advance 显式推进;action 内可再排新任务(errorReset→idle→fade 链)。
@MainActor
final class ManualScheduler: DelayScheduling {
    final class Entry {
        let fireAt: TimeInterval
        let label: String
        let action: @MainActor @Sendable () -> Void
        var cancelled = false
        init(fireAt: TimeInterval, label: String, action: @escaping @MainActor @Sendable () -> Void) {
            self.fireAt = fireAt
            self.label = label
            self.action = action
        }
    }

    private(set) var now: TimeInterval = 0
    private(set) var entries: [Entry] = []

    func after(_ delay: TimeInterval, label: String, _ action: @escaping @MainActor @Sendable () -> Void) -> DelayTask {
        let entry = Entry(fireAt: now + delay, label: label, action: action)
        entries.append(entry)
        return DelayTask { [weak entry] in entry?.cancelled = true }
    }

    var pendingLabels: [String] {
        entries.filter { !$0.cancelled }.map(\.label)
    }

    func advance(by seconds: TimeInterval) {
        advance(to: now + seconds)
    }

    func advance(to deadline: TimeInterval) {
        while let entry = entries.filter({ !$0.cancelled && $0.fireAt <= deadline }).min(by: { $0.fireAt < $1.fireAt }) {
            entries.removeAll { $0 === entry }
            now = max(now, entry.fireAt)
            entry.action()
        }
        now = max(now, deadline)
    }
}

// MARK: - 假面板(记录配置与调用)

@MainActor
final class FakePanel: SurfacePaneling {
    var ignoredMouseEvents: [Bool] = []
    let configuration: PanelRequest
    var isVisible = false
    var alphaValue: CGFloat = 1
    private(set) var orderFrontCount = 0
    private(set) var orderOutCount = 0
    private(set) var fadeOutCount = 0
    private(set) var fadeDurations: [TimeInterval] = []
    private(set) var fadeCompletions: [@MainActor @Sendable () -> Void] = []

    init(configuration: PanelRequest) {
        self.configuration = configuration
    }

    func show() {
        isVisible = true
        alphaValue = 1
        orderFrontCount += 1
    }

    func setIgnoresMouseEvents(_ ignores: Bool) { ignoredMouseEvents.append(ignores) }
    func orderOut() {
        isVisible = false
        orderOutCount += 1
    }

    /// 淡出不自动完成——由测试显式 completeFades() 驱动,
    /// 才能覆盖「淡出动画回调晚于下一次呈现」的打断场景。
    /// alpha 只由 show() 驱动(=1):被打断的迟回调不应覆盖复位后的透明度。
    func fadeOut(duration: TimeInterval, then completion: @escaping @MainActor @Sendable () -> Void) {
        fadeOutCount += 1
        fadeDurations.append(duration)
        fadeCompletions.append(completion)
    }

    func completeFades() {
        let completions = fadeCompletions
        fadeCompletions.removeAll()
        completions.forEach { $0() }
    }
}

/// 假定时器:记开/停,测试手动走一拍(代替 30Hz 时钟)
@MainActor
final class FakePointerPoller: PointerPolling {
    private(set) var isRunning = false
    private var onTick: (@MainActor () -> Void)?
    func start(_ tick: @escaping @MainActor () -> Void) {
        isRunning = true
        onTick = tick
    }

    func stop() {
        isRunning = false
        onTick = nil
    }

    func tick() { onTick?() }
}

/// 假指针:测试改位置
@MainActor
final class FakePointer {
    var location = NSPoint.zero
}

@MainActor
final class FakePanelFactory: PanelMaking {
    private(set) var requests: [PanelRequest] = []
    private(set) var panels: [FakePanel] = []
    private(set) var contentViews: [NSView] = []

    func makePanel(request: PanelRequest, contentView: NSView) -> SurfacePaneling {
        requests.append(request)
        contentViews.append(contentView)
        let panel = FakePanel(configuration: request)
        panels.append(panel)
        return panel
    }
}

// MARK: - 控制器行为(工单 I6 验收:状态机驱动 + 淡出定时器)

@MainActor
struct StatusPanelControllerTests {
    private func makeController(
        scheduler: ManualScheduler = ManualScheduler(),
        factory: FakePanelFactory = FakePanelFactory(),
        menuTitles: ReferenceBox<[String]>? = nil,
        poller: FakePointerPoller = FakePointerPoller(),
        pointer: FakePointer = FakePointer(),
        cardHit: (@MainActor (NSPoint) -> Bool?)? = nil
    ) -> StatusPanelController {
        StatusPanelController(
            scheduler: scheduler,
            factory: factory,
            menuUpdate: { update in menuTitles?.values.append(update.title) },
            pointerPoller: poller,
            pointerLocation: { pointer.location },
            cardHit: cardHit
        )
    }

    /// 测试侧引用盒子(closure sink 需要引用语义)
    final class ReferenceBox<Value> {
        var values: Value
        init(_ values: Value) { self.values = values }
    }

    @Test func dictatingPresentsPanelWithoutTimers() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "你"))

        #expect(factory.requests.count == 1)
        let panel = factory.panels[0]
        #expect(panel.isVisible)
        #expect(panel.alphaValue == 1)
        #expect(panel.orderFrontCount == 1)
        #expect(scheduler.pendingLabels.isEmpty)
    }

    @Test func panelRequestCarriesNonActivatingConfiguration() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)

        controller.show(.dictating(partial: "配置"))

        let request = factory.requests[0]
        #expect(request.styleMask == [.nonactivatingPanel, .borderless])
        #expect(request.level == .floating)
        #expect(request.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
        #expect(request.isOpaque == false)
        #expect(request.backgroundColorClear)
        #expect(request.ignoresMouseEvents)
        #expect(request.bottomMargin == 48)
    }

    // MARK: 放行卡可点(首帧即放行卡时穿透要关掉)

    @Test func firstShowAwaitingApprovalMakesPanelClickable() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)

        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))

        // 工厂按 request 建窗(默认穿透),建好后必须立即改成可点
        #expect(factory.requests[0].ignoresMouseEvents)
        #expect(factory.panels[0].ignoredMouseEvents.last == false)
    }

    @Test func approvingRestoresMousePassThrough() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)
        var decisions: [Bool] = []
        controller.gateChoices = choices(deny: { decisions.append(false) }, approve: { decisions.append(true) })

        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        controller.model.choices?.approve?()

        #expect(decisions == [true])
        #expect(factory.panels[0].ignoredMouseEvents.last == true)
    }

    @Test func denyingRestoresMousePassThrough() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)
        var decisions: [Bool] = []
        controller.gateChoices = choices(deny: { decisions.append(false) }, approve: { decisions.append(true) })

        controller.show(.thinking(detail: ""))
        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        #expect(factory.panels[0].ignoredMouseEvents.last == false)
        controller.model.choices?.deny()

        #expect(decisions == [false])
        #expect(factory.panels[0].ignoredMouseEvents.last == true)
    }

    @Test func alwaysAllowsAndRestoresPassThrough() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)
        var alwaysCount = 0
        controller.gateChoices = choices(always: GateAlwaysOption(scope: "命令头「git status」") { alwaysCount += 1 })
        controller.show(.awaitingApproval(.one(reason: "执行命令?\ngit status -s")))
        // 范围说明跟着按钮到了浮窗上:显示的是整条命令,记住的只是命令头
        #expect(controller.model.choices?.always?.scope == "命令头「git status」")
        controller.model.choices?.always?.choose()
        #expect(alwaysCount == 1)
        // 点过按钮就失效:连点第二下不再作数
        #expect(!controller.model.gateOpen)
        controller.model.choices?.always?.choose()
        #expect(alwaysCount == 1)
        #expect(factory.panels[0].ignoredMouseEvents.last == true)
        // 没有这一项时按钮与范围说明都不出
        controller.gateChoices = choices()
        controller.show(.awaitingApproval(.one(reason: "执行命令?\ngit status; rm -rf ~")))
        #expect(controller.model.choices?.always == nil)
    }

    @Test("本次一直同意:点了就调并让按钮失效;只问前台的卡不出「放行」")
    func conversationChoiceAnswersOnce() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)
        var count = 0
        controller.gateChoices = choices(conversation: GateAlwaysOption(scope: "用前台,不分应用") { count += 1 }, approve: nil)
        controller.show(.awaitingApproval(.one(reason: "要用前台操作「访达」吗?")))
        #expect(controller.model.choices?.conversation.scope == "用前台,不分应用")
        #expect(controller.model.choices?.approve == nil)
        controller.model.choices?.conversation.choose()
        controller.model.choices?.conversation.choose()
        #expect(count == 1)
        #expect(!controller.model.gateOpen)
    }

    @Test("交回空闲(超时、别处答了):按钮马上失效、鼠标穿透;卡的样子留到淡没,不闪成另一种")
    func idleClosesGateAndKeepsLook() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)
        var answers = 0
        controller.gateChoices = choices(deny: { answers += 1 }, always: GateAlwaysOption(scope: "快捷指令「倒计时」") { answers += 1 },
                                         approve: { answers += 1 })

        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        controller.show(.idle)

        #expect(!controller.model.gateOpen)
        controller.model.choices?.approve?()
        controller.model.choices?.deny()
        controller.model.choices?.always?.choose()
        #expect(answers == 0)
        #expect(factory.panels[0].ignoredMouseEvents.last == true)
        #expect(controller.model.form == .approvalCard)
        #expect(controller.model.choices?.always?.scope == "快捷指令「倒计时」")
    }

    @Test("放行、始终允许之后浮窗直接收起:不等 5 秒;淡没了再清场")
    func answeredGateFadesAtOnce() {
        for always in [false, true] {
            let scheduler = ManualScheduler()
            let factory = FakePanelFactory()
            let controller = makeController(scheduler: scheduler, factory: factory)
            // 放行中心收到回答就交回空闲
            controller.gateChoices = choices(always: GateAlwaysOption(scope: "命令头「ls」") { [weak controller] in controller?.show(.idle) },
                                             approve: { [weak controller] in controller?.show(.idle) })
            controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
            if always { controller.model.choices?.always?.choose() } else { controller.model.choices?.approve?() }
            scheduler.advance(by: 0)
            #expect(factory.panels[0].fadeOutCount == 1)
            #expect(controller.model.text == "执行命令?\nls")
            factory.panels[0].completeFades()
            #expect(!factory.panels[0].isVisible)
            #expect(controller.model.text == "")
        }
    }

    @Test("几件一起等放行:写件数,没有按钮,点击落到底下的应用")
    func severalApprovalsHaveNoButtons() {
        let factory = FakePanelFactory()
        let poller = FakePointerPoller()
        let controller = makeController(factory: factory, poller: poller)
        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        controller.show(.awaitingApproval(.several(count: 2)))
        #expect(controller.model.form == .approvalCount)
        #expect(controller.model.text == "2 件在等放行:在对话窗口里处理")
        #expect(!controller.model.gateOpen)
        #expect(!poller.isRunning)
        #expect(factory.panels[0].ignoredMouseEvents.last == true)
    }

    @Test func gatePollsPointerOnlyWhileButtonsShown() {
        let factory = FakePanelFactory()
        let poller = FakePointerPoller()
        let controller = makeController(factory: factory, poller: poller)

        controller.gateChoices = choices()
        controller.show(.thinking(detail: ""))
        #expect(!poller.isRunning)
        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        #expect(poller.isRunning)
        // 卡片位置不知道(假面板没上窗口):按可点处理
        poller.tick()
        #expect(factory.panels[0].ignoredMouseEvents.last == false)
        controller.model.choices?.approve?()
        #expect(!poller.isRunning)
        #expect(factory.panels[0].ignoredMouseEvents.last == true)

        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        #expect(poller.isRunning)
        controller.show(.idle)
        #expect(!poller.isRunning)
    }

    @Test func pointerMovingInAndOutOfCardTogglesPassThrough() {
        let factory = FakePanelFactory()
        let poller = FakePointerPoller()
        let pointer = FakePointer()
        let card = NSRect(x: 100, y: 100, width: 200, height: 80)
        let controller = makeController(factory: factory, poller: poller, pointer: pointer,
                                        cardHit: { card.contains($0) })
        controller.gateChoices = choices()
        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        let panel = factory.panels[0]
        #expect(panel.ignoredMouseEvents.last == false) // 出按钮:先整块可点

        pointer.location = NSPoint(x: 10, y: 10) // 卡外(出血区):穿透,点击落到底下的应用
        poller.tick()
        #expect(panel.ignoredMouseEvents.last == true)
        let afterOut = panel.ignoredMouseEvents.count
        poller.tick() // 没变:不重复设
        #expect(panel.ignoredMouseEvents.count == afterOut)

        pointer.location = NSPoint(x: 150, y: 120) // 移进卡片:可点
        poller.tick()
        #expect(panel.ignoredMouseEvents.last == false)
        pointer.location = NSPoint(x: 400, y: 120) // 再移出
        poller.tick()
        #expect(panel.ignoredMouseEvents.last == true)

        controller.model.choices?.deny() // 离开放行形态:停拍、整块穿透
        #expect(!poller.isRunning)
        let afterDeny = panel.ignoredMouseEvents.count
        poller.tick()
        #expect(panel.ignoredMouseEvents.count == afterDeny)
        #expect(panel.ignoredMouseEvents.last == true)
    }

    @Test func gateToggleForgetsCardFrame() {
        let model = CaptionModel()
        let measured = CGRect(x: 1, y: 2, width: 3, height: 4)
        model.cardFrame = measured
        model.gateOpen = true
        #expect(model.cardFrame == .zero) // 换形状:旧位置作废,量到前整块可点
        model.cardFrame = measured
        model.gateOpen = true // 值没变:不作废
        #expect(model.cardFrame == measured)
        model.gateOpen = false
        #expect(model.cardFrame == .zero)
    }

    // MARK: 只有玻璃卡可点

    /// 宿主是左上原点(NSHostingView 同款);卡片区域按宿主坐标给
    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    @Test func clicksOutsideCardFallThroughBleed() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let container = PanelContentContainerView(frame: parent.bounds)
        parent.addSubview(container)
        let hosting = FlippedView(frame: container.bounds)
        container.embed(hosting)
        hosting.frame = container.bounds
        container.hitRegion = { (CGRect(x: 30, y: 24, width: 140, height: 40), 10) }

        // 父视图左下原点:卡片占 y 36...76(= 100 - 24 - 40 ... 100 - 24)
        #expect(container.hitTest(NSPoint(x: 100, y: 56)) != nil)
        #expect(container.hitTest(NSPoint(x: 5, y: 5)) == nil) // 左下出血
        #expect(container.hitTest(NSPoint(x: 100, y: 90)) == nil) // 卡片上方出血
        #expect(container.hitTest(NSPoint(x: 31, y: 37)) == nil) // 圆角外的角落

        container.hitRegion = nil // 没报卡片位置:整块都可点
        #expect(container.hitTest(NSPoint(x: 5, y: 5)) != nil)
    }

    // MARK: 卡外出血

    @Test func bleedCoversDownwardShadow() {
        let bleed = CaptionSurfaceView.bleed
        #expect(bleed.bottom >= GlassCard.shadowRadius + GlassCard.shadowOffsetY)
        #expect(bleed.leading >= GlassCard.shadowRadius)
        #expect(bleed.trailing >= GlassCard.shadowRadius)
        #expect(bleed.top >= GlassCard.shadowRadius - GlassCard.shadowOffsetY)
    }

    @Test func windowDropsByExtraBottomBleedSoCardStaysPut() throws {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)

        controller.show(.dictating(partial: "位置"))

        let container = try #require(factory.contentViews[0] as? PanelContentContainerView)
        // 原四边 24 出血时窗口底距 48、卡片底距 72;底部出血加大后窗口下移同样多,卡片底距仍 72
        let cardBottom: CGFloat = container.bottomMargin + CaptionSurfaceView.bleed.bottom
        #expect(abs(cardBottom - 72) < 0.001)
    }

    @Test func partialStreamDoesNotRePresentPanel() {
        let factory = FakePanelFactory()
        let controller = makeController(factory: factory)

        controller.show(.dictating(partial: "你"))
        controller.show(.dictating(partial: "你好"))
        controller.show(.dictating(partial: "你好 world"))

        // 面板只 present 一次;partial 更新不重排(不跳闪的逻辑层保证)
        #expect(factory.panels.count == 1)
        #expect(factory.panels[0].orderFrontCount == 1)
    }

    @Test func idleSchedulesFadeAtExactlyFiveSeconds() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "话"))
        controller.show(.idle)

        #expect(scheduler.pendingLabels == ["fade"])
        scheduler.advance(by: 4.9)
        #expect(factory.panels[0].fadeOutCount == 0)
        #expect(factory.panels[0].isVisible)
        scheduler.advance(by: 0.1)
        #expect(factory.panels[0].fadeOutCount == 1)
        #expect(factory.panels[0].fadeDurations == [SurfaceTiming().fadeAnimationDuration])
        // 淡出动画未完成前不 orderOut
        #expect(factory.panels[0].orderOutCount == 0)
    }

    @Test func fadeCompletionOrdersOutPanel() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "结束"))
        controller.show(.idle)
        scheduler.advance(by: 5)
        factory.panels[0].completeFades()

        #expect(factory.panels[0].orderOutCount == 1)
        #expect(!factory.panels[0].isVisible)
    }

    @Test func errorAutoResetsToIdleThenFadesOut() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.error("boom"))
        #expect(scheduler.pendingLabels == ["errorReset"])
        #expect(factory.panels[0].isVisible)

        scheduler.advance(by: 10) // 10s 自动回 idle → 排定淡出
        #expect(scheduler.pendingLabels == ["fade"])
        #expect(factory.panels[0].fadeOutCount == 0)
        #expect(factory.panels[0].isVisible)

        scheduler.advance(by: 5) // 5s 后开始淡出
        factory.panels[0].completeFades()
        #expect(factory.panels[0].orderOutCount == 1)
        #expect(scheduler.pendingLabels.isEmpty)
    }

    @Test func errorToDictatingCancelsAutoReset() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.error("boom"))
        controller.show(.dictating(partial: "继续"))
        scheduler.advance(by: 60)

        #expect(factory.panels[0].isVisible)
        #expect(factory.panels[0].orderOutCount == 0)
        #expect(factory.panels[0].fadeOutCount == 0)
        #expect(scheduler.pendingLabels.isEmpty)
    }

    @Test func dictatingDuringPendingFadeCancelsIt() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "一"))
        controller.show(.idle) // 淡出挂起(5s 内)
        controller.show(.dictating(partial: "二")) // 热键重按,打断淡出
        scheduler.advance(by: 60)

        #expect(scheduler.pendingLabels.isEmpty)
        #expect(factory.panels[0].fadeOutCount == 0)
        #expect(factory.panels[0].isVisible)
        #expect(factory.panels[0].alphaValue == 1)
    }

    @Test func lateFadeCompletionAfterInterruptionIsIgnored() {
        // 淡出动画进行中来了新 dictating:迟到的完成回调不得把面板藏掉
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "一"))
        controller.show(.idle)
        scheduler.advance(by: 5) // 淡出已启动、未完成
        #expect(factory.panels[0].fadeOutCount == 1)

        controller.show(.dictating(partial: "二"))
        factory.panels[0].completeFades() // 迟到的完成回调

        #expect(factory.panels[0].orderOutCount == 0)
        #expect(factory.panels[0].isVisible)
        #expect(factory.panels[0].alphaValue == 1)
    }

    @Test func repeatedIdleDoesNotDuplicateFade() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.dictating(partial: "x"))
        controller.show(.idle)
        controller.show(.idle)
        #expect(scheduler.pendingLabels == ["fade"])
    }

    @Test func idleBeforeAnyPresentationDoesNothing() {
        let scheduler = ManualScheduler()
        let factory = FakePanelFactory()
        let controller = makeController(scheduler: scheduler, factory: factory)

        controller.show(.idle)
        #expect(factory.requests.isEmpty) // 面板未创建
        #expect(scheduler.pendingLabels.isEmpty) // 无定时器
    }

    @Test func menuTitleSinkReceivesPhaseTitles() {
        let titles = ReferenceBox<[String]>([])
        let controller = makeController(menuTitles: titles)

        controller.show(.dictating(partial: "hi"))
        controller.show(.idle)

        #expect(titles.values == ["Vela(听写中…)", "Vela"])
    }

    // MARK: - 显示在鼠标所在屏幕

    @Test func screenChoiceFollowsMouse() {
        let left = (frame: NSRect(x: -1920, y: 0, width: 1920, height: 1080), visible: NSRect(x: -1920, y: 0, width: 1920, height: 1050))
        let main = (frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visible: NSRect(x: 0, y: 70, width: 1512, height: 880))
        #expect(PanelRequest.visibleFrame(containing: NSPoint(x: -500, y: 300), among: [main, left]) == left.visible)
        #expect(PanelRequest.visibleFrame(containing: NSPoint(x: 700, y: 981), among: [main, left]) == main.visible)
        #expect(PanelRequest.visibleFrame(containing: NSPoint(x: 5000, y: 5000), among: [main, left]) == nil)
    }

    @Test func newSessionAnchorsToMouseScreenAndStaysDuringSession() throws {
        let factory = FakePanelFactory()
        let a = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let b = NSRect(x: -2000, y: 0, width: 2000, height: 1000)
        var target = a
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, targetFrame: { target })
        controller.show(.dictating(partial: ""))
        let container = try #require(factory.contentViews.first as? PanelContentContainerView)
        #expect(container.anchorFrame == a)

        target = b
        controller.show(.thinking(detail: "")) // 会话进行中:鼠标换屏也不跟着跳
        #expect(container.anchorFrame == a)

        controller.show(.idle)
        controller.show(.dictating(partial: "")) // 新会话:到鼠标所在屏
        #expect(container.anchorFrame == b)
        #expect(factory.panels.count == 1) // 仍是同一个面板,只换锚点
    }

    @Test func errorThenNewSessionReanchorsAndClears() throws {
        let factory = FakePanelFactory()
        let a = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let b = NSRect(x: -2000, y: 0, width: 2000, height: 1000)
        var target = a
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, targetFrame: { target })
        controller.show(.dictating(partial: ""))
        controller.show(.error("注入失败")) // 听写失败只发 error,10s 后才自动回 idle
        target = b
        controller.show(.dictating(partial: "")) // 10s 内在另一块屏重说:算新会话
        let container = try #require(factory.contentViews.first as? PanelContentContainerView)
        #expect(container.anchorFrame == b)
    }

    @Test func sessionBoundaryRule() {
        #expect(StatusPanelController.startsSession(.idle, .speaking(text: "x")))
        #expect(StatusPanelController.startsSession(.error("e"), .thinking(detail: "")))
        #expect(!StatusPanelController.startsSession(.error("e"), .error("f")))
        #expect(!StatusPanelController.startsSession(.thinking(detail: ""), .awaitingApproval(.one(reason: "x"))))
    }

    @Test func narrowerScreenRestartsWidthFloor() {
        let model = CaptionModel()
        model.fit(maxWidth: 1500)
        model.note(width: 1200)
        model.fit(maxWidth: 600)
        #expect(model.maxWidth == 600)
        #expect(model.stableMinWidth <= 600)
    }
}

import AppKit
import SwiftUI

/// 状态浮窗控制器(spec §4.13;票 I6 真实现)。
///
/// 单窗多态(CONTEXT.md「状态浮窗」):一个 nonactivating NSPanel 懒创建后常驻,
/// phase 只切内容与可见性,不开新窗。键盘焦点绝不离开用户当前 app:
/// - `.nonactivatingPanel` 样式;
/// - 子类重写 canBecomeKey == false(已知坑:nonactivating 的 NSPanel 默认仍可为 key);
/// - `orderFrontRegardless()` 呈现,从不 `makeKey()`;`ignoresMouseEvents = true`(M1 无交互)。
@MainActor
public final class StatusPanelController: StatusPresenting {
    private let scheduler: DelayScheduling
    private let factory: PanelMaking
    private let timing: SurfaceTiming
    private let request: PanelRequest
    private let menuUpdateSink: (@MainActor (MenuBarUpdate) -> Void)?
    /// 新会话开场时浮窗落在哪块屏(可用区域);默认取鼠标所在屏
    private let targetFrame: @MainActor () -> NSRect?
    /// 门控放行回调(任务卡放行中心注入;面板「放行/拒绝」按钮触发)
    public var onGateDecision: (@MainActor (Bool) -> Void)?
    /// 放行卡「始终允许」这一项(放行中心注入;nil = 这条规则不能始终允许,卡上不出这个按钮,ADR-0025)
    public var onGateAlways: GateAlwaysOption?
    /// 玻璃卡摆定了(窗口尺寸或位置变了)就报一次:卡的屏幕坐标(AppKit 底左原点,不含投影的出血)
    /// 与锚定屏的可用区域。浮窗隐藏时不报。指点工具栏靠它把自己摆在卡旁(ADR-0019 决策 2)
    public var onCardLayout: (@MainActor (_ card: NSRect, _ visible: NSRect) -> Void)?

    /// 让读屏念一句(测试换掉)
    var announce: @MainActor (String) -> Void = { ScreenReader.announce($0) }

    /// 浮窗内容模型(模块内可见:测试经它触发放行/拒绝按钮回调)
    let model = CaptionModel()
    private var panel: SurfacePaneling?
    private var container: PanelContentContainerView?
    /// 放行期间定时读指针位置切穿透(卡片里可点,卡外让点击落到底下的应用)
    private let pointerPoller: PointerPolling
    /// 指针的屏幕位置(测试注入)
    private let pointerLocation: @MainActor () -> NSPoint
    /// 屏幕点是否在玻璃卡里(nil = 不知道;默认问容器,测试注入)
    private let cardHit: (@MainActor (NSPoint) -> Bool?)?
    /// 上一拍是否在卡片里:值变了才改窗口穿透
    private var pointerInsideCard: Bool?
    private var phase: SessionPhase = .idle
    private var fadeTask: DelayTask?
    private var errorResetTask: DelayTask?
    /// 淡出代际:淡出动画的完成回调可能晚于下一次呈现,靠它判废
    private var fadeGeneration = 0

    /// 常规入口(App/I7 组装用):主队列时钟 + 真面板工厂。
    /// `menuUpdate`:点开菜单后第一行的 sink(标题 + 随状态切换的图标)。
    public convenience init(menuUpdate: (@MainActor (MenuBarUpdate) -> Void)? = nil) {
        self.init(
            scheduler: MainQueueDelayScheduler(),
            factory: RealPanelFactory(),
            menuUpdate: menuUpdate
        )
    }

    /// 测试入口:注入假时钟与假面板工厂。
    init(
        scheduler: DelayScheduling,
        factory: PanelMaking,
        timing: SurfaceTiming = SurfaceTiming(),
        request: PanelRequest = PanelRequest(),
        menuUpdate: (@MainActor (MenuBarUpdate) -> Void)? = nil,
        targetFrame: @escaping @MainActor () -> NSRect? = PanelRequest.mouseScreenVisibleFrame,
        pointerPoller: PointerPolling? = nil,
        pointerLocation: @escaping @MainActor () -> NSPoint = { NSEvent.mouseLocation },
        cardHit: (@MainActor (NSPoint) -> Bool?)? = nil
    ) {
        self.pointerPoller = pointerPoller ?? LivePointerPoller()
        self.pointerLocation = pointerLocation
        self.cardHit = cardHit
        self.scheduler = scheduler
        self.factory = factory
        self.timing = timing
        self.request = request
        self.menuUpdateSink = menuUpdate
        self.targetFrame = targetFrame
    }

    /// 释放即停掉放行期间的定时读指针(定时器也随 poller 释放而停,这里显式再停一次)
    isolated deinit {
        pointerPoller.stop()
    }

    // MARK: StatusPresenting

    public func show(_ phase: SessionPhase) {
        let previous = self.phase
        let plan = TransitionPlanner.plan(from: previous, to: phase, timing: timing)
        self.phase = phase

        // 菜单栏联动(App 侧接线在 I7)
        menuUpdateSink?(phase.menuUpdate)

        if plan.cancelFade {
            fadeTask?.cancel()
            fadeTask = nil
        }
        if plan.cancelErrorReset {
            errorResetTask?.cancel()
            errorResetTask = nil
        }

        // 内容先行(同形态 partial 更新也要刷新字幕)
        apply(phase, previous: previous)
        announceError(phase, after: previous)

        if plan.presentPanel {
            presentPanel(newSession: Self.startsSession(previous, phase))
        }
        if let errorResetAfter = plan.errorResetAfter {
            scheduleErrorReset(after: errorResetAfter)
        }
        if let fadeAfter = plan.fadeAfter {
            scheduleFade(after: fadeAfter)
        }
    }

    /// 进入出错时让读屏念一次;同一条重放不重念。待放行不在这里念,由放行中心那边按请求编号念(ApprovalAnnouncer)
    private func announceError(_ phase: SessionPhase, after previous: SessionPhase) {
        guard case .error(let message) = phase, phase != previous else { return }
        announce("出错:\(message)")
    }

    public func showHeard(_ text: String?) {
        model.heard = text
    }

    // MARK: 内容形态

    /// 会话边界:从空闲进入任意可见形态;或上一场停在「出错」(10s 自动复位前)时又开始收音/思考。
    /// 新会话清场并按鼠标所在屏重新锚定。
    static func startsSession(_ previous: SessionPhase, _ next: SessionPhase) -> Bool {
        switch (previous, next) {
        case (.idle, _): true
        case (.error, .dictating), (.error, .thinking): true
        default: false
        }
    }

    private func apply(_ phase: SessionPhase, previous: SessionPhase) {
        switch phase {
        case .dictating(let partial):
            if Self.startsSession(previous, phase) {
                // idle→dictating 视为新会话:清上一轮残留,宽度重新积累
                model.beginSession(text: partial)
            } else {
                // 同形态 partial 流式 / 续听:不重置宽度
                model.text = partial
            }
            model.form = .dictation
            model.showGateButtons = false
        case .thinking(let detail):
            let text = detail.isEmpty ? "思考中…" : detail
            if Self.startsSession(previous, phase) { model.beginSession(text: text) }
            model.form = .thinking
            model.text = text
            model.showGateButtons = false
        case .executing(let label, let awaitingApproval):
            model.form = .executing
            model.text = label
            model.showGateButtons = awaitingApproval
            if awaitingApproval {
                model.approveAction = { [weak self] in self?.gateDecided(true) }
                model.denyAction = { [weak self] in self?.gateDecided(false) }
                // 范围说明与回调一起给浮窗:卡上写了范围就一定有按钮
                if let option = onGateAlways {
                    model.alwaysOption = GateAlwaysOption(scope: option.scope) { [weak self] in
                        self?.gateSettled()
                        option.choose()
                    }
                } else {
                    model.alwaysOption = nil
                }
            } else {
                // 工具滚动列表滚入当前条(最近 3 条;工单 07 拍板 #3)
                model.pushToolLine(label)
                model.approveAction = nil
                model.denyAction = nil
                model.alwaysOption = nil
            }
        case .speaking(let text):
            model.form = .speaking
            model.text = text
            model.showGateButtons = false
        case .error(let message):
            model.form = .error
            model.text = message
            model.showGateButtons = false
        case .idle:
            // 淡出期间保留最后文案,给用户看终稿/错误信息;放行按钮撤掉(没人在等了,按了也无效)
            if model.showGateButtons {
                model.showGateButtons = false
                model.approveAction = nil
                model.denyAction = nil
                model.alwaysOption = nil
            }
        }
        // 放行按钮需要鼠标;其余形态鼠标穿透(面板绝不抢键盘焦点)。
        // 首帧时面板还没建(panel 为 nil),由 ensurePanel 建好后按当前模型补设
        syncMousePassThrough()
    }

    /// 穿透跟着放行按钮走:无按钮穿透、停掉定时读指针;有按钮先整块可点,之后每拍按指针是否在卡片里细分
    private func syncMousePassThrough() {
        guard model.showGateButtons else {
            pointerPoller.stop()
            pointerInsideCard = nil
            panel?.setIgnoresMouseEvents(true)
            return
        }
        if pointerInsideCard == nil { panel?.setIgnoresMouseEvents(false) }
        pointerPoller.start { [weak self] in self?.trackPointer() }
    }

    /// 指针在卡片里才拦点击;卡片位置不知道(刚换形状还没量到、没上窗口)按可点处理。值变了才动窗口
    private func trackPointer() {
        guard model.showGateButtons else { return }
        let point = pointerLocation()
        let inside = (cardHit.map { $0(point) } ?? container?.cardContains(screenPoint: point)) ?? true
        guard inside != pointerInsideCard else { return }
        pointerInsideCard = inside
        panel?.setIgnoresMouseEvents(!inside)
    }

    /// 放行/拒绝:先撤按钮恢复穿透,再回调放行中心。
    private func gateDecided(_ approved: Bool) {
        gateSettled()
        onGateDecision?(approved)
    }

    /// 放行卡上的按钮按过:先撤按钮恢复穿透(不回调放行中心的是「始终允许」,它有自己的回调)
    private func gateSettled() {
        model.showGateButtons = false
        syncMousePassThrough()
    }

    // MARK: 面板

    private func presentPanel(newSession: Bool) {
        // 使可能在飞行中的淡出完成回调失效(回调里检查代际)
        fadeGeneration += 1
        let panel = ensurePanel()
        // 新会话开场才换屏:会话进行中鼠标移到别的屏也不跟着跳(放行按钮不挪位)
        if newSession { anchor(to: targetFrame()) }
        panel.show()
        // 换屏的立即布局发生在隐藏中(防旧屏闪一帧),走不到「可见才报」的转发:
        // show 之后直接补报一次,这一场的卡位置现在就在手上
        reportCardLayout()
    }

    /// 量一次卡位置往上报(show 之后补报用;容器报来的走 report(card:visible:))
    private func reportCardLayout() {
        guard let container,
              let card = container.cardScreenFrame(),
              let visible = container.anchorFrame ?? PanelRequest.primaryScreen()?.visibleFrame else { return }
        report(card: card, visible: visible)
    }

    private func report(card: NSRect, visible: NSRect) {
        onCardLayout?(card, visible)
    }

    /// 锚到某块屏的可用区域:字幕换行宽度按该屏算,下一次布局吸附到该屏底部中央。
    private func anchor(to frame: NSRect?) {
        let frame = frame ?? PanelRequest.primaryScreen()?.visibleFrame
        model.fit(maxWidth: ((frame?.width ?? 1280) * 0.6).rounded(.down))
        container?.anchorFrame = frame
        container?.needsLayout = true
        container?.layoutSubtreeIfNeeded() // 立即吸附到新屏:隐藏中的窗口 show 时不在旧屏闪一帧
    }

    private func ensurePanel() -> SurfacePaneling {
        if let panel { return panel }

        let container = PanelContentContainerView()
        // 卡外底部出血比四边对称口径多出的部分让窗口下移,卡片离屏幕底的距离不变
        container.bottomMargin = request.bottomMargin - CaptionSurfaceView.bottomBleedGrowth
        // 只有玻璃卡可点:卡外出血区(投影画布)不拦点击
        container.hitRegion = { [model] in
            model.cardFrame.isEmpty ? nil : (model.cardFrame, DesignTokens.Radius.xl)
        }
        // 卡摆定往上报;浮窗隐藏时不用报(工具栏只在会话期要位置,而会话期面板是可见的)
        container.onCardLayout = { [weak self] card, visible in
            guard let self, self.panel?.isVisible == true else { return }
            self.report(card: card, visible: visible)
        }
        self.container = container
        anchor(to: targetFrame())

        let hosting = SelfSizingHostingView(
            rootView: CaptionSurfaceView(model: model)
        )
        hosting.sizingOptions = [.intrinsicContentSize]
        container.embed(hosting)

        let panel = factory.makePanel(request: request, contentView: container)
        self.panel = panel
        // 工厂按 request 建窗(默认穿透);首帧就是放行卡时要立即改成可点,否则按钮点不到。
        // 新窗口没有「上一拍」:忘掉旧的在卡片里与否,保证这次一定设一遍
        pointerInsideCard = nil
        syncMousePassThrough()
        return panel
    }

    // MARK: 定时

    private func scheduleFade(after delay: TimeInterval) {
        fadeTask = scheduler.after(delay, label: "fade") { [weak self] in
            self?.fadeFired()
        }
    }

    private func scheduleErrorReset(after delay: TimeInterval) {
        errorResetTask = scheduler.after(delay, label: "errorReset") { [weak self] in
            self?.errorResetFired()
        }
    }

    /// error 10s 自动回 idle(→ 随即排定 5s 淡出)
    private func errorResetFired() {
        errorResetTask = nil
        guard case .error(_) = phase else { return }
        show(.idle)
    }

    private func fadeFired() {
        fadeTask = nil
        guard let panel, panel.isVisible else { return }
        fadeGeneration += 1
        let generation = fadeGeneration
        panel.fadeOut(duration: timing.fadeAnimationDuration) { [weak self] in
            guard let self, generation == self.fadeGeneration else { return } // 已被新形态打断
            self.panel?.orderOut()
            self.model.endSession()
        }
    }
}

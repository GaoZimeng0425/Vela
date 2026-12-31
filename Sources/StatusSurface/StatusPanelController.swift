import AppKit
import SwiftUI

/// 状态浮窗控制器(spec §4.13;票 I6 真实现)。
///
/// 单窗多态(CONTEXT.md「状态浮窗」):一个 nonactivating NSPanel 懒创建后常驻,
/// phase 只切内容与可见性,不开新窗。键盘焦点绝不离开用户当前 app:
/// - `.nonactivatingPanel` 样式;
/// - 子类重写 canBecomeKey == false(已知坑:nonactivating 的 NSPanel 默认仍可为 key);
/// - `orderFrontRegardless()` 呈现,从不 `makeKey()`;`ignoresMouseEvents = true`(放行卡与问卡例外,指针在卡里才接;拖拽图标哪种样子都接)。
/// 唯一的例外:用户点了问卡的输入行,浮窗借键盘到交了、离开了为止(ADR-0070);应用始终不激活。
@MainActor
public final class StatusPanelController: StatusPresenting {
    private let scheduler: DelayScheduling
    private let factory: PanelMaking
    private let timing: SurfaceTiming
    private let request: PanelRequest
    private let menuUpdateSink: (@MainActor (MenuBarUpdate) -> Void)?
    /// 新会话开场时浮窗落在哪块屏(可用区域);默认取鼠标所在屏
    private let targetFrame: @MainActor () -> NSRect?
    /// 放行卡上的几项,放行中心设
    public var gateChoices: GateChoices?
    /// 玻璃卡摆定了(窗口尺寸或位置变了)就报一次:卡的屏幕坐标(AppKit 底左原点,不含投影的出血)
    /// 与锚定屏的可用区域。浮窗隐藏时不报。指点工具栏靠它把自己摆在卡旁(ADR-0019 决策 2)
    public var onCardLayout: (@MainActor (_ card: NSRect, _ visible: NSRect) -> Void)?

    /// 用户开始、不再在问卡的输入行里写字,成对地报:写的时候 Esc 归输入行,组装根据此让出会话期的打断键,
    /// 不然离开输入行、取消拼音候选的那一下会把这一轮停掉
    public var onWritingChanged: (@MainActor (Bool) -> Void)?

    /// 让读屏念一句(测试换掉)
    var announce: @MainActor (String) -> Void = { ScreenReader.announce($0) }

    /// 浮窗内容模型(模块内可见:测试经它触发放行/拒绝按钮回调)
    let model = CaptionModel()
    private var panel: SurfacePaneling?
    private var container: PanelContentContainerView?
    /// 在屏上时定时读指针位置切穿透(卡片里可点,卡外让点击落到底下的应用)
    private let pointerPoller: PointerPolling
    /// 指针的屏幕位置(测试注入)
    private let pointerLocation: @MainActor () -> NSPoint
    /// 屏幕点是否在玻璃卡里(nil = 不知道;默认问容器,测试注入)
    private let cardHit: (@MainActor (NSPoint) -> Bool?)?
    /// 上一拍接不接点击:值变了才改窗口穿透
    private var catchesMouse: Bool?
    /// 拖到的位置存在哪
    private let placeStore: PanelPlaceStore
    /// 正拖着:按下时指针在哪、窗口左下角在哪
    private var drag: (pointer: NSPoint, origin: NSPoint)?
    private var phase: SessionPhase = .idle
    /// 念过的那张问卡:被收音、放行盖住再回来不重念
    private var announcedQuestion: String?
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
            menuUpdate: menuUpdate,
            placeStore: .defaults(.standard)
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
        cardHit: (@MainActor (NSPoint) -> Bool?)? = nil,
        placeStore: PanelPlaceStore = PanelPlaceStore()
    ) {
        self.placeStore = placeStore
        self.pointerPoller = pointerPoller ?? LivePointerPoller()
        self.pointerLocation = pointerLocation
        self.cardHit = cardHit
        self.scheduler = scheduler
        self.factory = factory
        self.timing = timing
        self.request = request
        self.menuUpdateSink = menuUpdate
        self.targetFrame = targetFrame
        model.beginWriting = { [weak self] in self?.beginWriting() }
        model.endWriting = { [weak self] in self?.endWriting() }
        model.onGrip = { [weak self] in self?.gripEvent($0) }
    }

    /// 释放即停掉定时读指针(定时器也随 poller 释放而停,这里显式再停一次)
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
        announceNotice(phase, after: previous)
        announceQuestion(phase)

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

    /// 告知出来时让读屏念一次
    private func announceNotice(_ phase: SessionPhase, after previous: SessionPhase) {
        guard case .notice(let message) = phase, phase != previous else { return }
        announce(message)
    }

    /// 问卡挂出来时让读屏念一次
    private func announceQuestion(_ phase: SessionPhase) {
        guard case .awaitingAnswer(let card) = phase, card.id != announcedQuestion else { return }
        announcedQuestion = card.id
        announce("想问你:\(card.question)")
    }

    /// 进入出错时让读屏念一次;同一条重放不重念。待放行不在这里念,由放行中心那边按请求编号念(ApprovalAnnouncer)
    private func announceError(_ phase: SessionPhase, after previous: SessionPhase) {
        guard case .error(let message) = phase, phase != previous else { return }
        announceError(message)
    }

    /// 出错念的那一句只在这里写:上浮窗的(上面)与不上浮窗的(对话窗口里打字的那一轮)都走它
    public func announceError(_ message: String) {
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
        case (.error, .dictating), (.error, .thinking), (.notice, .dictating): true
        default: false
        }
    }

    private func apply(_ phase: SessionPhase, previous: SessionPhase) {
        // 换成别的样子之前先把键盘还了:不然放行卡一出来,正在打的字就按到它身上
        if phase != previous { endWriting() }
        switch phase {
        case .dictating, .thinking:
            // 新会话:清上一轮残留,宽度重新积累;同一场里的流式更新、续听不重置宽度
            if Self.startsSession(previous, phase) { model.beginSession() }
        case .notice:
            if Self.startsSession(previous, phase) { model.beginSession() }
        case .idle, .awaitingApproval, .awaitingAnswer, .speaking, .error: break
        }
        model.show(phase)
        switch phase {
        case .awaitingApproval(.one): openGate()
        case .awaitingAnswer(let card): openQuestion(card)
        default: model.gateOpen = false
        }
        // 放行按钮与问卡需要鼠标;其余形态除了拖拽图标都穿透。
        // 首帧时面板还没建(panel 为 nil),由 ensurePanel 建好后按当前模型补设
        syncMousePassThrough()
    }

    /// 有按钮:先整块可点,之后每拍按指针是否在卡片里细分;没有按钮:只有拖拽图标接点击
    private func syncMousePassThrough() {
        if !model.gateOpen {
            trackPointer()
        } else if catchesMouse == nil {
            panel?.setIgnoresMouseEvents(false)
        }
    }

    /// 按指针在哪儿切穿透;卡片位置不知道(刚换形状还没量到、没上窗口)时,有按钮的按可点处理。值变了才动窗口
    private func trackPointer() {
        guard drag == nil else {
            // 拖到一半卡换了样子,松手那一下可能没人接:自己看一眼
            if NSEvent.pressedMouseButtons & 1 == 0 { gripEvent(.released) }
            return
        }
        let point = pointerLocation()
        let overCard = cardHit.map { $0(point) } ?? container?.cardContains(screenPoint: point)
        if model.isPointerOverCard != (overCard ?? false) { model.isPointerOverCard = overCard ?? false }
        let catches = model.gateOpen ? overCard ?? true : container?.gripContains(screenPoint: point) ?? false
        guard let panel, catches != catchesMouse else { return }
        catchesMouse = catches
        panel.setIgnoresMouseEvents(!catches)
    }

    /// 挂出按钮:新的一张卡先整块可点
    private func openButtons() {
        if !model.gateOpen { catchesMouse = nil }
        model.gateOpen = true
    }

    // MARK: 拖动

    /// 拖拽图标上的动作:按住拖动,松手记住,双击回到底部中间
    private func gripEvent(_ event: PanelGripEvent) {
        guard let container else { return }
        switch event {
        case .pressed:
            guard let origin = container.window?.frame.origin else { return }
            drag = (pointerLocation(), origin)
        case .moved:
            guard let drag else { return }
            let pointer = pointerLocation()
            if let screen = targetFrame(), screen != container.anchorFrame { anchor(to: screen) } // 拖到了另一块屏
            container.drag(to: NSPoint(x: drag.origin.x + pointer.x - drag.pointer.x, y: drag.origin.y + pointer.y - drag.pointer.y))
        case .released:
            guard drag != nil else { return }
            drag = nil
            placeStore.save(container.place)
        case .doubleClicked:
            drag = nil
            container.place = nil
            placeStore.save(nil)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
        }
    }

    /// 放行卡上的按钮接上放行中心:给了哪几项就出哪几个;范围说明与回调一起给浮窗,卡上写了范围就一定有按钮
    private func openGate() {
        model.choices = gateChoices.map { given in
            return GateChoices(
                deny: { [weak self] in self?.answerGate { given.deny() } },
                always: given.always.map { answering($0) },
                approve: { [weak self] in self?.answerGate { given.approve() } })
        }
        openButtons()
    }

    /// 问卡接上问人中心:内容与草稿原样,作答走同一个「只算一次」
    private func openQuestion(_ card: QuestionCard) {
        model.question = card.gated { [weak self] in self?.answerGate($0) }
        openButtons()
    }

    /// 用户点了问卡的输入行:这时才借键盘
    private func beginWriting() {
        guard model.gateOpen, model.form == .question else { return }
        panel?.borrowKeyboard()
        setWriting(true)
    }

    /// 不写了(交了、按了 Esc、卡被盖住或收走):键盘还回去,写了一半的留在卡上
    private func endWriting() {
        guard model.isWriting else { return }
        setWriting(false)
        panel?.returnKeyboard()
    }

    private func setWriting(_ isWriting: Bool) {
        guard model.isWriting != isWriting else { return }
        model.isWriting = isWriting
        onWritingChanged?(isWriting)
    }

    private func answering(_ option: GateAlwaysOption) -> GateAlwaysOption {
        GateAlwaysOption(scope: option.scope) { [weak self] in self?.answerGate(option.choose) }
    }

    /// 答一次:先让按钮失效、恢复穿透,再告诉放行中心。答过了的(连点、正在淡出)不再作数
    private func answerGate(_ answer: @MainActor () -> Void) {
        guard model.gateOpen else { return }
        endWriting()
        model.gateOpen = false
        syncMousePassThrough()
        answer()
    }

    // MARK: 面板

    private func presentPanel(newSession: Bool) {
        // 使可能在飞行中的淡出完成回调失效(回调里检查代际)
        fadeGeneration += 1
        let panel = ensurePanel()
        // 新会话开场才换屏:会话进行中鼠标移到别的屏也不跟着跳(放行按钮不挪位)
        if newSession { anchor(to: targetFrame()) }
        model.isOnScreen = true
        panel.show()
        // 换屏的立即布局发生在隐藏中(防旧屏闪一帧),走不到「可见才报」的转发:
        // show 之后直接补报一次,这一场的卡位置现在就在手上
        reportCardLayout()
        pointerPoller.start { [weak self] in self?.trackPointer() }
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
        container.bleed = CaptionSurfaceView.bleed
        container.place = placeStore.load()
        container.gripRegion = { [model] in model.gripFrame }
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
        panel.onKeyboardLost = { [weak self] in self?.setWriting(false) }
        // 工厂按 request 建窗(默认穿透);首帧就是放行卡时要立即改成可点,否则按钮点不到。
        // 新窗口没有「上一拍」:忘掉旧的在卡片里与否,保证这次一定设一遍
        catchesMouse = nil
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
        guard drag == nil else { return scheduleFade(after: 1) } // 正拖着:放手再收
        fadeGeneration += 1
        let generation = fadeGeneration
        panel.fadeOut(duration: timing.fadeAnimationDuration) { [weak self] in
            guard let self, generation == self.fadeGeneration else { return } // 已被新形态打断
            self.panel?.orderOut()
            self.pointerPoller.stop()
            self.model.isPointerOverCard = false
            self.model.isOnScreen = false
            self.model.endSession()
        }
    }
}

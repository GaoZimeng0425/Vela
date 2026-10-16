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
    private let menuTitleSink: (@MainActor (String) -> Void)?

    private let model = CaptionModel()
    private var panel: SurfacePaneling?
    private var phase: SessionPhase = .idle
    private var fadeTask: DelayTask?
    private var errorResetTask: DelayTask?
    /// 淡出代际:淡出动画的完成回调可能晚于下一次呈现,靠它判废
    private var fadeGeneration = 0

    /// 常规入口(App/I7 组装用):主队列时钟 + 真面板工厂。
    /// `menuTitle`:菜单栏联动文案 sink(M1:听写中菜单项文案变化)。
    public convenience init(menuTitle: (@MainActor (String) -> Void)? = nil) {
        self.init(
            scheduler: MainQueueDelayScheduler(),
            factory: RealPanelFactory(),
            menuTitle: menuTitle
        )
    }

    /// 测试入口:注入假时钟与假面板工厂。
    init(
        scheduler: DelayScheduling,
        factory: PanelMaking,
        timing: SurfaceTiming = SurfaceTiming(),
        request: PanelRequest = PanelRequest(),
        menuTitle: (@MainActor (String) -> Void)? = nil
    ) {
        self.scheduler = scheduler
        self.factory = factory
        self.timing = timing
        self.request = request
        self.menuTitleSink = menuTitle
    }

    // MARK: StatusPresenting

    public func show(_ phase: SessionPhase) {
        let previous = self.phase
        let plan = TransitionPlanner.plan(from: previous, to: phase, timing: timing)
        self.phase = phase

        // 菜单栏联动(M1;App 侧接线在 I7)
        menuTitleSink?(phase.menuTitle)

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

        if plan.presentPanel {
            presentPanel()
        }
        if let errorResetAfter = plan.errorResetAfter {
            scheduleErrorReset(after: errorResetAfter)
        }
        if let fadeAfter = plan.fadeAfter {
            scheduleFade(after: fadeAfter)
        }
    }

    // MARK: 内容形态

    private func apply(_ phase: SessionPhase, previous: SessionPhase) {
        switch phase {
        case .dictating(let partial):
            if case .idle = previous {
                // idle→dictating 视为新会话:清上一轮残留,宽度重新积累
                model.beginDictation(partial: partial)
            } else {
                // dictating→dictating(partial 流式)/ error→dictating(同会话续听):不重置宽度
                model.form = .dictation
                model.text = partial
            }
        case .error(let message):
            model.form = .error
            model.text = message
        case .idle:
            break  // 淡出期间保留最后文案,给用户看终稿/错误信息
        }
    }

    // MARK: 面板

    private func presentPanel() {
        // 使可能在飞行中的淡出完成回调失效(回调里检查代际)
        fadeGeneration += 1
        ensurePanel().show()
    }

    private func ensurePanel() -> SurfacePaneling {
        if let panel { return panel }

        let screen = PanelRequest.primaryScreen()
        model.maxWidth = ((screen?.visibleFrame.width ?? 1280) * 0.6).rounded(.down)

        let container = PanelContentContainerView()
        container.anchorScreen = screen
        container.bottomMargin = request.bottomMargin

        let hosting = NSHostingView(rootView: CaptionSurfaceView(model: model))
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        let panel = factory.makePanel(request: request, contentView: container)
        self.panel = panel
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
            guard let self, generation == self.fadeGeneration else { return }  // 已被新形态打断
            self.panel?.orderOut()
            self.model.endSession()
        }
    }
}

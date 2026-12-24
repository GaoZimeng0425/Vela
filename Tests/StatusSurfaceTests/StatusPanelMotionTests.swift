import Testing
@testable import StatusSurface

/// 图标的循环动画只在浮窗在屏上时开着:藏起来的窗口里动画照样每帧重排,Vela 闲着也占一成多 CPU(2026-12-24 实测)
@MainActor
struct StatusPanelMotionTests {
    private let scheduler = ManualScheduler()
    private let factory = FakePanelFactory()

    private func makeController() -> StatusPanelController {
        let controller = StatusPanelController(scheduler: scheduler, factory: factory, pointerPoller: FakePointerPoller())
        controller.announce = { _ in } // 出错会叫读屏念,测试里不真念
        return controller
    }

    @Test("淡没、藏起来之后停;再出现照常", arguments: [
        SessionPhase.dictating(partial: "你好"), .thinking(detail: "想"), .awaitingApproval(.one(reason: "执行命令?\nls")), .speaking(text: "好了"),
    ])
    func stopsOnceHidden(phase: SessionPhase) {
        let controller = makeController()
        #expect(!controller.model.isOnScreen) // 还没出现过
        controller.show(phase)
        #expect(controller.model.isOnScreen)
        controller.show(.idle)
        scheduler.advance(by: 5)
        #expect(controller.model.isOnScreen) // 正在淡出,还看得见
        factory.panels[0].completeFades()
        #expect(!factory.panels[0].isVisible)
        #expect(!controller.model.isOnScreen)
        controller.show(.thinking(detail: "又一轮"))
        #expect(controller.model.isOnScreen)
    }

    @Test("淡出途中来了新的状态:一直开着,迟到的收尾不把它关掉")
    func keepsRunningWhenFadeIsInterrupted() {
        let controller = makeController()
        controller.show(.thinking(detail: "想"))
        controller.show(.idle)
        scheduler.advance(by: 5)
        controller.show(.dictating(partial: "再说一句"))
        factory.panels[0].completeFades()
        #expect(factory.panels[0].isVisible)
        #expect(controller.model.isOnScreen)
    }

    @Test("出错自己收起也停")
    func stopsAfterError() {
        let controller = makeController()
        controller.show(.error("麦克风未授权"))
        scheduler.advance(by: 10) // 自动回空闲
        scheduler.advance(by: 5)
        factory.panels[0].completeFades()
        #expect(!controller.model.isOnScreen)
    }
}

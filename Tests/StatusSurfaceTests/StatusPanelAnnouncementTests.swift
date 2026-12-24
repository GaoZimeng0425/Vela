import Testing
@testable import StatusSurface

/// 出错时读屏念一次。待放行由放行中心那边按请求编号念(ApprovalAnnouncer),浮窗不念,免得一件念两遍
@MainActor
@Suite("浮窗的读屏播报", .timeLimit(.minutes(1)))
struct StatusPanelAnnouncementTests {
    private final class Heard { var lines: [String] = [] }

    private func makeController(_ heard: Heard) -> StatusPanelController {
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: FakePanelFactory(), targetFrame: { nil })
        controller.announce = { heard.lines.append($0) }
        return controller
    }

    @Test("进入出错念一次,同一条再显示不重念;换了一条、或者中间做过别的又出错,各念一次")
    func announcesEachErrorOnce() {
        let heard = Heard()
        let controller = makeController(heard)
        controller.show(.thinking(detail: ""))
        controller.show(.error("连不上模型"))
        controller.show(.error("连不上模型"))
        #expect(heard.lines == ["出错:连不上模型"])
        controller.show(.error("麦克风未授权"))
        #expect(heard.lines == ["出错:连不上模型", "出错:麦克风未授权"])
        controller.show(.thinking(detail: ""))
        controller.show(.error("麦克风未授权"))
        #expect(heard.lines == ["出错:连不上模型", "出错:麦克风未授权", "出错:麦克风未授权"])
    }

    @Test("不上浮窗的出错:经仲裁照样念一次,浮窗不出现,正显示着的也不变")
    func announcesWithoutShowing() {
        let heard = Heard()
        let factory = FakePanelFactory()
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, targetFrame: { nil })
        controller.announce = { heard.lines.append($0) }
        let arbiter = StatusArbiter(panel: controller)
        arbiter.presenter(for: .mainAgent).announceError("大脑出错:连不上模型")
        #expect(heard.lines == ["出错:大脑出错:连不上模型"])
        #expect(factory.panels.isEmpty)
        arbiter.presenter(for: .capture).show(.dictating(partial: "说"))
        arbiter.presenter(for: .mainAgent).announceError("又断了")
        #expect(heard.lines == ["出错:大脑出错:连不上模型", "出错:又断了"])
        #expect(controller.model.text == "说")
    }

    @Test("听写、执行、播报、待放行、收起:浮窗都不念")
    func quietOtherwise() {
        let heard = Heard()
        let controller = makeController(heard)
        for phase in [SessionPhase.dictating(partial: "你好"), .thinking(detail: "点击"), .awaitingApproval(.one(reason: "执行命令?\nls")),
                      .awaitingApproval(.several(count: 2)), .speaking(text: "好了"), .idle] { controller.show(phase) }
        #expect(heard.lines.isEmpty)
        controller.show(.error("断了"))
        #expect(heard.lines == ["出错:断了"])
    }
}

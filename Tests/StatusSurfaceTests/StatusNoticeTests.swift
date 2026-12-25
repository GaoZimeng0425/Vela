import Testing
import TestWaits
@testable import StatusSurface

/// 浮窗上的一句告知(StatusArbiter.inform):让位于放行、收音、出错,被盖住只补最近一条
@MainActor
@Suite("StatusArbiter 告知", .timeLimit(.minutes(1)))
struct StatusNoticeTests {
    typealias Panel = StatusArbiterTests.Panel

    private func rig(hold: Duration = .seconds(3600)) -> (Panel, StatusArbiter) {
        let panel = Panel()
        return (panel, StatusArbiter(panel: panel, errorHold: hold))
    }

    @Test("主 Agent 在忙也立刻显示;期间它的新帧只记下")
    func shownOverAgent() {
        let (panel, arbiter) = rig()
        let main = arbiter.presenter(for: .mainAgent)
        main.show(.thinking(detail: "想"))
        arbiter.inform("正在用")
        main.show(.thinking(detail: "还在想"))
        #expect(panel.shown == [.thinking(detail: "想"), .notice("正在用")])
        main.show(.idle) // 不把告知收掉
        #expect(panel.shown.last == .notice("正在用"))
    }

    @Test("停够了重放当前最前那一路;没有就回空闲")
    func replaysAfterHold() async {
        let (panel, arbiter) = rig(hold: .zero)
        let main = arbiter.presenter(for: .mainAgent)
        main.show(.thinking(detail: "想"))
        arbiter.inform("一")
        await panel.until { panel.shown.last == .thinking(detail: "想") }
        main.show(.idle)
        arbiter.inform("二")
        #expect(panel.shown.last == .notice("二"))
        await panel.until { panel.shown.last == .idle }
    }

    @Test("放行、收音在显示:先记着,收了再补,只补最近一条", arguments: [StatusArbiter.Source.approval, .capture])
    func deferredWhileBusy(source: StatusArbiter.Source) {
        let (panel, arbiter) = rig()
        let busy = arbiter.presenter(for: source)
        busy.show(.dictating(partial: "忙"))
        arbiter.inform("正在用")
        arbiter.inform("用完了")
        #expect(panel.shown == [.dictating(partial: "忙")])
        busy.show(.idle)
        #expect(panel.shown == [.dictating(partial: "忙"), .notice("用完了")])
    }

    @Test("盖住它的那一路收了、后面还有一路在忙:补告知而不是停在后面那一路")
    func flushedWhenLowerLeads() {
        let (panel, arbiter) = rig()
        arbiter.presenter(for: .mainAgent).show(.thinking(detail: "想"))
        let approval = arbiter.presenter(for: .approval)
        approval.show(.awaitingApproval(.one(reason: "等")))
        arbiter.inform("用完了")
        approval.show(.idle)
        #expect(panel.shown.last == .notice("用完了"))
    }

    @Test("出错在显示:先记着,出错停够了再补")
    func deferredBehindError() async {
        let (panel, arbiter) = rig(hold: .zero)
        arbiter.notice("坏了")
        arbiter.inform("用完了")
        #expect(panel.shown == [.error("坏了")])
        await panel.until { panel.shown.last == .idle }
        #expect(panel.shown == [.error("坏了"), .notice("用完了"), .idle])
    }

    @Test("显示期间来了放行、收音、出错:立刻让开,之后不补")
    func yieldsAndIsDropped() {
        for interrupt in [SessionPhase.awaitingApproval(.one(reason: "等")), .dictating(partial: "说"), .error("坏")] {
            let (panel, arbiter) = rig()
            arbiter.inform("告知")
            let other = arbiter.presenter(for: .capture)
            other.show(interrupt)
            #expect(panel.shown == [.notice("告知"), interrupt])
            other.show(.idle)
            #expect(panel.shown.filter { $0 == .notice("告知") }.count == 1)
        }
    }
}

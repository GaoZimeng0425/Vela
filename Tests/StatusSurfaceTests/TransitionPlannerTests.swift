import Testing
@testable import StatusSurface

/// phase 状态机迁移表(纯逻辑;工单 I6 验收)
@MainActor
struct TransitionPlannerTests {
    @Test func idleToDictatingPresentsAndCancelsEverything() {
        let plan = TransitionPlanner.plan(from: .idle, to: .dictating(partial: "你"))
        #expect(plan.presentPanel)
        #expect(plan.cancelFade)
        #expect(plan.cancelErrorReset)
        #expect(plan.fadeAfter == nil)
        #expect(plan.errorResetAfter == nil)
    }

    @Test func dictatingToDictatingDoesNotRePresent() {
        // partial 流式更新:不重新 present(避免 orderFront/宽度重排引起跳闪)
        let plan = TransitionPlanner.plan(from: .dictating(partial: "你"), to: .dictating(partial: "你好"))
        #expect(!plan.presentPanel)
        #expect(!plan.cancelFade)
        #expect(plan.cancelErrorReset) // 防御:若有残留错误复位一并清掉
    }

    @Test func dictatingToIdleSchedulesFiveSecondFade() {
        let plan = TransitionPlanner.plan(from: .dictating(partial: "hi"), to: .idle)
        #expect(!plan.presentPanel)
        #expect(plan.fadeAfter == 5)
        #expect(plan.cancelErrorReset)
    }

    @Test("放行答完(拒绝、超时、停止也一样)交回空闲:马上淡出,不再挂 5 秒")
    func approvalToIdleFadesAtOnce() {
        for wait in [ApprovalWait.one(reason: "执行命令?\nls"), .several(count: 2)] {
            let plan = TransitionPlanner.plan(from: .awaitingApproval(wait), to: .idle)
            #expect(plan.fadeAfter == 0)
            #expect(!plan.presentPanel)
        }
    }

    @Test("告知停够了交回空闲:马上淡出")
    func noticeToIdleFadesAtOnce() {
        #expect(TransitionPlanner.plan(from: .idle, to: .notice("用完了")).presentPanel)
        #expect(TransitionPlanner.plan(from: .notice("用完了"), to: .idle).fadeAfter == 0)
    }

    @Test func errorToIdleSchedulesFadeAndCancelsReset() {
        let plan = TransitionPlanner.plan(from: .error("boom"), to: .idle)
        #expect(plan.fadeAfter == 5)
        #expect(plan.cancelErrorReset)
    }

    @Test func idleToErrorSchedulesTenSecondAutoReset() {
        let plan = TransitionPlanner.plan(from: .idle, to: .error("boom"))
        #expect(plan.presentPanel)
        #expect(plan.errorResetAfter == 10)
        #expect(plan.fadeAfter == nil)
        #expect(plan.cancelFade) // 挂起的淡出不能在错误展示期间突然收窗
    }

    @Test func errorToErrorReplacesResetTimer() {
        let plan = TransitionPlanner.plan(from: .error("a"), to: .error("b"))
        #expect(!plan.presentPanel)
        #expect(plan.cancelErrorReset)
        #expect(plan.errorResetAfter == 10)
    }

    @Test func errorToDictatingPresentsAndCancelsReset() {
        let plan = TransitionPlanner.plan(from: .error("boom"), to: .dictating(partial: "重"))
        #expect(plan.presentPanel)
        #expect(plan.cancelErrorReset)
        #expect(plan.errorResetAfter == nil)
        #expect(plan.fadeAfter == nil)
    }

    @Test func idleToIdleIsNoop() {
        // 已有挂起淡出不受影响;面板已隐藏则无事可做
        let plan = TransitionPlanner.plan(from: .idle, to: .idle)
        #expect(plan == .none)
    }

    @Test func timingIsInjectable() {
        var timing = SurfaceTiming()
        timing.fadeDelay = 2
        timing.errorAutoResetDelay = 7
        #expect(TransitionPlanner.plan(from: .dictating(partial: "x"), to: .idle, timing: timing).fadeAfter == 2)
        #expect(TransitionPlanner.plan(from: .idle, to: .error("e"), timing: timing).errorResetAfter == 7)
    }

    // MARK: 菜单栏联动文案(M1)

    @Test func menuTitleReflectsPhase() {
        #expect(SessionPhase.idle.menuTitle == "Vela")
        #expect(SessionPhase.dictating(partial: "").menuTitle == "Vela(听写中…)")
        for wait in [ApprovalWait.one(reason: "r"), .several(count: 2)] {
            #expect(SessionPhase.awaitingApproval(wait).menuUpdate == MenuBarUpdate(title: "Vela(待放行)", icon: "hand.raised.fill"))
        }
        #expect(SessionPhase.error("x").menuTitle == "Vela(出错)")
    }
}

import Testing
import TestWaits
@testable import StatusSurface

/// 浮窗按来源排先后:放行 > 收音 > 主 Agent > 干活 Agent 重试 > 空闲
@MainActor
@Suite("StatusArbiter", .timeLimit(.minutes(1)))
struct StatusArbiterTests {
    final class Panel: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var onGateAlways: GateAlwaysOption?
        var shown: [SessionPhase] = [] { didSet { wake() } }
        var heard: [String?] = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
        func showHeard(_ text: String?) { heard.append(text) }

        /// 等到浮窗上显示的满足条件:每上一帧重查一次,不看墙钟;实现退化(不再上帧)时到点记一条失败(记在调用处),不再挂住
        func until(_ condition: @escaping () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.boundedOnMain(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
        }

        private func unboundedUntil(_ condition: () -> Bool) async {
            while !condition() {
                await withCheckedContinuation { waiters.append($0) }
            }
        }

        private func wake() {
            let ready = waiters
            waiters = []
            ready.forEach { $0.resume() }
        }
    }

    @Test("收音结束回空闲时主 Agent 在跑:浮窗接着显示主 Agent,不回空闲")
    func captureIdleFallsBackToMain() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let main = arbiter.presenter(for: .mainAgent)
        let capture = arbiter.presenter(for: .capture)
        main.show(.thinking(detail: "想"))
        capture.show(.dictating(partial: "说"))
        main.show(.thinking(detail: "还在想"))  // 排在后面:先记着,不显示
        capture.show(.idle)
        #expect(panel.shown == [.thinking(detail: "想"), .dictating(partial: "说"), .thinking(detail: "还在想")])
        main.show(.idle)
        #expect(panel.shown.last == .idle)
    }

    @Test("放行排最前:收音不盖掉放行那屏、不清按钮;放行收起后接着显示收音")
    func approvalOutranksCapture() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let approval = arbiter.presenter(for: .approval)
        let capture = arbiter.presenter(for: .capture)
        approval.onGateDecision = { _ in }
        approval.onGateAlways = GateAlwaysOption(scope: "命令头「git status」") {}
        approval.show(.executing(label: "执行命令?", awaitingApproval: true))
        capture.show(.dictating(partial: "说"))
        capture.show(.idle)
        #expect(panel.shown == [.executing(label: "执行命令?", awaitingApproval: true)])
        #expect(panel.onGateDecision != nil)
        // 范围说明原样带到浮窗
        #expect(panel.onGateAlways?.scope == "命令头「git status」")
        capture.show(.dictating(partial: "又说"))
        approval.onGateDecision = nil
        approval.onGateAlways = nil
        approval.show(.executing(label: "已放行,执行中…", awaitingApproval: false))
        approval.show(.idle)
        #expect(panel.shown.suffix(2) == [.executing(label: "已放行,执行中…", awaitingApproval: false), .dictating(partial: "又说")])
        #expect(arbiter.leadingSource == .capture)
    }

    @Test("排在后面的一路回空闲:不动浮窗")
    func lowerIdleIgnored() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        arbiter.presenter(for: .mainAgent).show(.thinking(detail: ""))
        arbiter.presenter(for: .capture).show(.dictating(partial: ""))
        arbiter.presenter(for: .mainAgent).show(.idle)
        #expect(panel.shown == [.thinking(detail: ""), .dictating(partial: "")])
    }

    @Test("干活 Agent 的重试排最后(ADR-0026 4.1):主 Agent 说话时不盖掉,主 Agent 回空闲才显示它;它回空闲浮窗才回空闲")
    func workerRetryRanksLast() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let main = arbiter.presenter(for: .mainAgent)
        let retry = arbiter.presenter(for: .workerRetry)
        #expect(StatusArbiter.Source.workerRetry < .mainAgent && .mainAgent < .capture && .capture < .approval)
        main.show(.thinking(detail: "想"))
        retry.show(.thinking(detail: "模型连不上,第 1 次重试"))  // 排在最后:先记着,不上浮窗
        #expect(panel.shown == [.thinking(detail: "想")])
        main.show(.idle)
        #expect(panel.shown.last == .thinking(detail: "模型连不上,第 1 次重试"))
        retry.show(.idle)
        #expect(panel.shown.last == .idle)
    }

    @Test("出错是一时的:排在前面的没在说话就显示,之后不占位")
    func errorsDoNotStick() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let main = arbiter.presenter(for: .mainAgent)
        let capture = arbiter.presenter(for: .capture)
        main.show(.thinking(detail: ""))
        capture.show(.error("收音失败"))
        #expect(panel.shown.last == .error("收音失败"))
        #expect(arbiter.leadingSource == .mainAgent)
        arbiter.presenter(for: .approval).show(.executing(label: "等放行", awaitingApproval: true))
        main.show(.error("大脑出错"))
        #expect(panel.shown.last == .executing(label: "等放行", awaitingApproval: true))
    }


    @Test("不属于任何一路的提示:有人在说话就不盖,那一路回空闲时补显示;都空闲时直接显示")
    func noticeDeferred() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let approval = arbiter.presenter(for: .approval)
        approval.onGateDecision = { _ in }
        approval.show(.executing(label: "等放行", awaitingApproval: true))
        arbiter.notice("路由表有错")
        #expect(panel.shown == [.executing(label: "等放行", awaitingApproval: true)])
        #expect(panel.onGateDecision != nil)
        #expect(arbiter.pendingError == "路由表有错")
        approval.show(.idle)
        #expect(panel.shown.last == .error("路由表有错"))
        #expect(arbiter.pendingError == nil)
        arbiter.notice("又一条")
        #expect(panel.shown.last == .error("又一条"))
    }

    @Test("被盖住的出错:前面那一路说完、轮到后面的那一路时补显示,过一会儿再重放后面那一路")
    func coveredErrorShownLater() async {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .zero)
        let approval = arbiter.presenter(for: .approval)
        let main = arbiter.presenter(for: .mainAgent)
        approval.show(.executing(label: "等放行", awaitingApproval: true))
        main.show(.thinking(detail: "想"))
        arbiter.presenter(for: .capture).show(.error("收音失败"))
        #expect(panel.shown == [.executing(label: "等放行", awaitingApproval: true)])
        approval.show(.idle)
        #expect(Array(panel.shown.suffix(2)) == [.thinking(detail: "想"), .error("收音失败")])
        #expect(arbiter.pendingError == nil)
        await panel.until { panel.shown.last == .thinking(detail: "想") }
    }

    @Test("出错显示过后重放当前最前那一路的状态:浮窗不停在出错上")
    func errorThenReplayLeader() async {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .zero)
        let main = arbiter.presenter(for: .mainAgent)
        main.show(.thinking(detail: "想"))
        arbiter.presenter(for: .capture).show(.error("收音失败"))
        #expect(panel.shown.last == .error("收音失败"))
        await panel.until { panel.shown.last == .thinking(detail: "想") }
    }

    @Test("出错显示期间有新帧:只记下不上浮窗(出错不被立刻盖掉),到期重放最新的那一帧")
    func framesDuringHoldDeferred() async {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .seconds(3600))
        let main = arbiter.presenter(for: .mainAgent)
        main.show(.thinking(detail: "想"))
        arbiter.presenter(for: .capture).show(.error("收音失败"))
        main.show(.thinking(detail: "还在想"))
        main.show(.executing(label: "派活", awaitingApproval: false))
        #expect(panel.shown == [.thinking(detail: "想"), .error("收音失败")])
        main.show(.idle)  // 都空闲:不收起出错
        #expect(panel.shown.last == .error("收音失败"))
        // 放行例外:等放行的那屏立即上
        arbiter.presenter(for: .approval).show(.executing(label: "等放行", awaitingApproval: true))
        #expect(panel.shown.last == .executing(label: "等放行", awaitingApproval: true))

        let quick = Panel()
        let short = StatusArbiter(panel: quick, errorHold: .zero)
        let shortMain = short.presenter(for: .mainAgent)
        shortMain.show(.thinking(detail: "想"))
        short.presenter(for: .capture).show(.error("收音失败"))
        shortMain.show(.thinking(detail: "最新"))
        #expect(quick.shown.last == .error("收音失败"))
        await quick.until { quick.shown.last == .thinking(detail: "最新") }
    }

    @Test("出错显示期间:收音说话立即上浮窗;主 Agent 的帧仍延后")
    func captureBreaksHold() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .seconds(3600))
        let main = arbiter.presenter(for: .mainAgent)
        main.show(.thinking(detail: "想"))
        arbiter.notice("路由表有错")  // 有人在说话:先记着
        main.show(.error("大脑出错"))  // 主 Agent 出错:不占位,显示并开始 hold
        #expect(panel.shown.last == .error("大脑出错"))
        main.show(.thinking(detail: "再想"))
        #expect(panel.shown.last == .error("大脑出错"))
        arbiter.presenter(for: .capture).show(.dictating(partial: "说"))
        #expect(panel.shown.last == .dictating(partial: "说"))
    }

    @Test("放行例外结束出错显示后:被放行盖住的出错等放行回空闲才补显示")
    func coveredByApprovalAfterBreak() {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .seconds(3600))
        let approval = arbiter.presenter(for: .approval)
        arbiter.notice("先出一条")
        approval.show(.executing(label: "等放行", awaitingApproval: true))
        #expect(panel.shown.last == .executing(label: "等放行", awaitingApproval: true))
        arbiter.presenter(for: .mainAgent).show(.error("大脑出错"))
        #expect(panel.shown.last == .executing(label: "等放行", awaitingApproval: true))
        #expect(arbiter.pendingError == "大脑出错")
        approval.show(.idle)
        #expect(panel.shown.last == .error("大脑出错"))
        #expect(arbiter.pendingError == nil)
    }
}

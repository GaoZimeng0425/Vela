import SessionCore
import StatusSurface

// 主 Agent 这一轮的状态上不上状态浮窗:要念的总上;人在这台 Mac 上起的,对话窗口没开着时上——窗口开着就在窗口里看。
// 窗口中途关了,从当前状态接着显示;开了,浮窗当场收起。

extension MainAgentRunner {
    private var showsOnPanel: Bool { turnSpeaks || (turnStartedHere && !isChatOpen()) }

    /// 这一轮换了状态
    func present(_ phase: SessionPhase) {
        turnPhase = phase
        guard showsOnPanel || isOnPanel else { return }
        isOnPanel = phase != .idle
        status.show(phase)
    }

    /// 对话窗口开了或关了(组装根叫):正在跑的这一轮上浮窗或撤下来
    public func refreshPanel() {
        guard turnPhase != .idle, showsOnPanel != isOnPanel else { return }
        isOnPanel = showsOnPanel
        status.show(isOnPanel ? turnPhase : .idle)
    }

    /// 人在这台 Mac 上起的:说的、打的,或根是它们的事件(派出去的活回来了)。手机发来的不算,人不在这台 Mac 前
    static func startedHere(_ input: MainAgentInput) -> Bool {
        input.source == .voice || input.source == .text || input.root?.type.hasPrefix("input.") == true
    }

    /// 一场对话的最后一轮在办哪件事(进程退出时没做完的那一轮用):人在这台 Mac 上说的原话,或任务结果的标题;
    /// 别的来源、读不出来的为 nil。日志里没记根,任务结果分不出是谁起的,都算
    static func lastTurnAsked(in events: [SessionEvent]) -> String? {
        for event in events.reversed() {
            if case .turnStart = event.data { return nil }
            guard case .userMessage(let message) = event.data, event.surfaceOp == .append else { continue }
            let input = fallbackInput(message)
            if [.voice, .text, .task].contains(input.source) { return input.display }
        }
        return nil
    }
}

import SessionCore
import StatusSurface

// 主 Agent 这一轮在哪儿看得到:要念的上状态浮窗;人在这台 Mac 上起的、不念的,在对话窗口里看,窗口关着时看对话小卡。

extension MainAgentRunner {
    /// 这一轮换了状态:要念的才上浮窗
    func present(_ phase: SessionPhase) {
        guard turnSpeaks else { return }
        isOnPanel = phase != .idle
        status.show(phase)
    }

    /// 重新算一遍 `isTypedTurnRunning`,变了才报
    func refreshTypedTurn(isRunning: Bool) {
        let typed = isRunning && turnStartedHere && !turnSpeaks
        guard typed != isTypedTurnRunning else { return }
        isTypedTurnRunning = typed
        onTypedTurnChanged?()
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

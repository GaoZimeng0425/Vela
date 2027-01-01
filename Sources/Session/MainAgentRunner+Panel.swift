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

    /// 一场对话的最后一轮在办哪件事(进程退出时没做完的那一轮用):人说的原话,或来源标签的标题。
    /// 哪种来源都算:被停掉的事总要让人知道。这一轮还没读进话的为 nil
    static func lastTurnAsked(in events: [SessionEvent]) -> String? {
        for event in events.reversed() {
            if case .turnStart = event.data { return nil }
            guard case .userMessage(let message) = event.data, event.surfaceOp == .append else { continue }
            return fallbackInput(message).display
        }
        return nil
    }
}

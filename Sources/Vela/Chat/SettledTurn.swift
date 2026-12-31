import SwiftUI

/// 画这一轮用到的全部状态。`turnBody` 里多读了什么,这里就要跟着多记什么,不然那一样变了画面不跟
struct SettledTurnState: Equatable {
    let turn: ChatTurns.Turn
    let override: Bool?
    let openGroups: Set<Int>
    let openTools: Set<Int>
    let pinnedID: Int?
    let conversationID: String?
    let workedSeconds: TimeInterval?
    /// 工具卡上的「替你说一句」还给不给、点过哪几句(ADR-0069);没有卡的轮是 nil
    let cards: Cards?

    struct Cards: Equatable {
        let offersSaying: Bool
        let sayings: Set<ToolCardSaying>
    }
}

/// 一轮的画面。这一轮用到的东西都没变就不重算:流式每来几个字整个列表都要刷新一遍,只有正在写的那一轮该动
struct SettledTurn<Content: View>: View, @MainActor Equatable {
    /// nil:每次都重算
    let state: SettledTurnState?
    @ViewBuilder let content: () -> Content

    var body: some View { content() }

    static func == (old: Self, new: Self) -> Bool { new.state != nil && old.state == new.state }
}

extension ChatView {
    /// 跑完了、也没有任务卡的轮才认「没变」:在跑的每一下都在变;任务卡读的是另一份数据
    func settledState(of turn: ChatTurns.Turn, offersSaying: Bool) -> SettledTurnState? {
        let messages = turn.items.flatMap { item in
            switch item {
            case .history(let messages): messages
            case .shown(let message): [message]
            case .card(let messages): messages
            }
        }
        guard !turn.isRunning, !messages.contains(where: { if case .task = $0.kind { true } else { $0.id == feed.draftID } }) else { return nil }
        let ids = Set(messages.map(\.id))
        return SettledTurnState(turn: turn, override: historyOverrides[turn.firstID], openGroups: openGroups.intersection(ids),
                                openTools: openTools.intersection(ids), pinnedID: pinnedID.flatMap { ids.contains($0) ? $0 : nil },
                                conversationID: feed.conversationID,
                                workedSeconds: turn.duration ?? clocks.workedSeconds(of: turn.firstID, isLive: false, now: .now),
                                cards: messages.contains { $0.card != nil }
                                    ? .init(offersSaying: offersSaying, sayings: cardSayings.filter { ids.contains($0.cardID) }) : nil)
    }
}

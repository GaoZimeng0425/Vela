import AgentCore
import AppKit
import Session
import SwiftUI

/// 对话窗口里的工具卡(ADR-0069)接的线:点按钮等于在对话里打字发出去一句,看原文用的还是那几行工具行
extension ChatView {
    /// `spoken`:这一轮之后从卡上说过的话(`ChatTurns.liveCardTurns`);nil = 已经聊过别的,「替你说一句」不给了
    @ViewBuilder
    func toolCard(_ messages: [ChatFeed.Message], spoken: Set<String>?) -> some View {
        if let first = messages.first, let card = ToolCard.merged(messages.compactMap(\.card)) {
            let isOpen = messages.contains { openTools.contains($0.id) }
            ToolCardRow(card: card, isDetailOpen: isOpen, actions: ToolCardActions(
                offersSaying: spoken != nil,
                said: (spoken ?? []).union(cardSayings.filter { $0.cardID == first.id }.map(\.text)),
                say: { text in
                    // 点两下只发一句:按钮变灰要等下一次刷新
                    guard !taskActions.covered, cardSayings.insert(ToolCardSaying(cardID: first.id, text: text)).inserted else { return }
                    onSend(text, [], nil)
                },
                openCalendar: Self.openCalendarApp,
                // 开着的全收起来;都收着的全打开
                toggleDetail: { for message in messages where openTools.contains(message.id) == isOpen { toggleTool(message.id) } },
                // 只停住列表,不记「点开了一处」:展开之后收不回去,记了就永远等不到「全收起来」
                showedAll: { scrollScratch.follow.jumpRequested() }
            ), approvals: taskActions.approvals, questions: taskActions.questions) {
                VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
                    ForEach(messages) { message in
                        if let text = ActivityText(tool: message.kind) { toolRow(message, text) }
                    }
                }
            }
            .id(first.id)
        }
    }

    /// 只打开日历应用:苹果没有公开的办法定位到某一条日程(2026-12-31 查过 EventKit 与开发者论坛)
    private static func openCalendarApp() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

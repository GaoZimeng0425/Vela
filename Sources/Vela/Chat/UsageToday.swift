import enum AgentCore.TokenCount // 整个引进来,AgentCore.Observation 会和 @Observable 展开的同名模块撞上
import Foundation
import Observation
import Session
import StatusSurface
import SwiftUI

/// 对话窗口右上角的今日用量:今天一共用了多少 token,点一下进设置「用量」页(2027-01-01 用户要求,docs/design/chat-window.md「顶栏」)。
/// 单放一个可观察对象,与 `TodoCapsuleOffer` 同一个理由:数变了只有这一粒重画
@MainActor
@Observable
final class UsageTodayOffer {
    /// 今天一共多少;nil = 还没算出来,不出
    private(set) var total: Int?
    let open: @MainActor () -> Void
    private let rows: @MainActor () async -> [UsageRow]

    init(open: @escaping @MainActor () -> Void, rows: @escaping @MainActor () async -> [UsageRow]) {
        self.open = open
        self.rows = rows
    }

    /// 重算;口径与「用量」页的「今日」是同一份每日账
    func refresh() async {
        let today = UsageRow.day(of: Date())
        let sum = await rows().filter { $0.day == today }.reduce(0) { $0 + $1.tally.total }
        if total != sum { total = sum }
    }
}

/// 顶栏上那一粒:「今日 1.2M」。窗口窄、挤不下时先去掉「今日」,再不行就不出,不挤左边的上下文占用
struct UsageTodayButton: View {
    let offer: UsageTodayOffer

    var body: some View {
        if let total = offer.total {
            let amount = TokenCount.short(total)
            ViewThatFits(in: .horizontal) {
                button("今日 \(amount)", amount, inset: DesignTokens.Spacing.sm)
                button(amount, amount, inset: DesignTokens.Spacing.xs)
                Color.clear.frame(width: 0, height: 0)
            }
        }
    }

    private func button(_ text: String, _ amount: String, inset: CGFloat) -> some View {
        Button(action: offer.open) {
            Text(text)
                .font(DesignTokens.Typography.label.monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, inset)
                .frame(height: ChatView.iconButtonHit) // 与置顶同高,不撑高顶栏
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle())
        .foregroundStyle(SurfaceColors.secondaryText)
        .help("今日用了 \(amount) token,点开看用量")
        .accessibilityLabel("今日用量 \(amount),打开用量页")
    }
}

/// 什么时候重算今日用量:窗口出来时、一轮开始或跑完时、有任务结束时、过了零点时
struct UsageTodayRefresh: ViewModifier {
    private struct Moment: Equatable {
        let isRunning: Bool
        let finishedTasks: Int
    }

    let offer: UsageTodayOffer?
    @ObservedObject var feed: ChatFeed

    func body(content: Content) -> some View {
        content
            .task(id: Moment(isRunning: feed.isRunning, finishedTasks: feed.tasks.values.count { $0.stage.isFinished })) {
                await offer?.refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
                Task { await offer?.refresh() }
            }
    }
}

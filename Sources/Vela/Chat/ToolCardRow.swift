import AgentCore
import Session
import StatusSurface
import SwiftUI

/// 从工具卡上点出去的一句:哪张卡上的哪一句。点过的按钮变灰(ADR-0069 第 12 条)
struct ToolCardSaying: Hashable {
    let cardID: Int
    let text: String
}

/// 画一张工具卡要的状态与动作。对话窗口给真的,界面预览给空的
struct ToolCardActions {
    /// 这张卡还给不给「替你说一句」的按钮(只有最近一轮的给)
    var offersSaying = true
    /// 这张卡上点过的话
    var said: Set<String> = []
    var say: @MainActor (String) -> Void = { _ in }
    var openCalendar: @MainActor () -> Void = {}
    /// 点开、收起看这次调用的原文
    var toggleDetail: () -> Void = {}
    /// 「还有 N 件」点开了
    var showedAll: () -> Void = {}
}

/// 消息列表里的一张工具卡(ADR-0069;界面说明见 docs/design/chat-window.md「工具卡」):标题、几行、卡底按钮。
/// 内容由工具给(`ToolCard`),这里是唯一的画法。先显示 5 行,多的点一下在原处展开;点标题看这次调用的原文
struct ToolCardRow<Detail: View>: View {
    let card: ToolCard
    let isDetailOpen: Bool
    let actions: ToolCardActions
    /// 审批卡、问卡盖着输入卡片时「替你说一句」点不了,与打字同一条规矩
    var approvals: TaskCardApprover?
    var questions: QuestionCenter?
    @ViewBuilder let detail: () -> Detail

    @State private var showsAll = false
    @State private var hovering = false

    /// 先显示几行
    private static var foldedRows: Int { 5 }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            header
            WaitingCover(approvals: approvals, questions: questions) { covering in
                rows(canSay: covering == nil)
            }
            if card.rows.count > Self.foldedRows, !showsAll {
                DisclosureButton {
                    showsAll = true
                    actions.showedAll()
                } label: { quietLine("还有 \(card.rows.count + card.dropped - Self.foldedRows) 件") }
            } else if card.dropped > 0 {
                Text("另有 \(card.dropped) 件没列出").font(DesignTokens.Typography.label.weight(.regular)).foregroundStyle(SurfaceColors.secondaryText)
            }
            if let footer = card.footer { button(footer, in: nil, canSay: true) }
            if isDetailOpen { detail().transition(.opacity) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(SurfaceColors.fill))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
    }

    private var header: some View {
        DisclosureButton(toggle: actions.toggleDetail) {
            HStack(spacing: 4) {
                Text(card.title).font(DesignTokens.Typography.bodyStrong).foregroundStyle(SurfaceColors.text).lineLimit(1).truncationMode(.tail)
                DisclosureChevron(open: isDetailOpen).foregroundStyle(SurfaceColors.secondaryText).opacity(isDetailOpen || hovering ? 1 : 0)
            }
            .frame(maxWidth: .infinity, minHeight: ActivityMetrics.minHitHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .onHover { hovering = $0 }
        .accessibilityLabel("\(card.title),\(isDetailOpen ? "收起" : "展开")这次调用的原文")
    }

    private func rows(canSay: Bool) -> some View {
        let shown = showsAll ? card.rows : Array(card.rows.prefix(Self.foldedRows))
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DesignTokens.Spacing.sm, verticalSpacing: DesignTokens.Spacing.sm) {
            // 行只会接着往后加,拿第几行当身份
            ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                GridRow {
                    if card.rows.contains(where: { $0.lead != nil }) {
                        Text(row.lead ?? "").font(DesignTokens.Typography.label.weight(.regular).monospacedDigit()).foregroundStyle(SurfaceColors.secondaryText)
                            .fixedSize()
                    }
                    words(of: row).frame(maxWidth: .infinity, alignment: .leading)
                    if let action = row.button { button(action, in: row, canSay: canSay) }
                }
            }
        }
    }

    /// 正文与次要文字:放得下排一行,放不下次要文字换到下一行
    private func words(of row: ToolCard.Row) -> some View {
        let text = Text(row.text).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
        let note = row.note.map { Text($0).font(DesignTokens.Typography.label.weight(.regular)).foregroundStyle(SurfaceColors.secondaryText) }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) { text; note }.lineLimit(1)
            VStack(alignment: .leading, spacing: 2) { text.lineLimit(2); note?.lineLimit(2) }.fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }

    /// 「替你说一句」只在最近一轮的卡上有,「打开」一直有
    @ViewBuilder
    private func button(_ button: ToolCard.Button, in row: ToolCard.Row?, canSay: Bool) -> some View {
        switch button.action {
        case .say(let text):
            if actions.offersSaying {
                capsule(button.title, enabled: canSay && !actions.said.contains(text)) { actions.say(text) }
                    .accessibilityLabel([button.title, row?.text].compactMap(\.self).joined(separator: ":"))
                    .help(text)
            }
        case .openCalendar:
            capsule(button.title, enabled: true, run: actions.openCalendar)
        }
    }

    private func capsule(_ title: String, enabled: Bool, run: @escaping @MainActor () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(DesignTokens.Typography.label)
                .foregroundStyle(enabled ? SurfaceColors.text : SurfaceColors.disabledText)
                .padding(.horizontal, 10)
                .frame(minHeight: ActivityMetrics.minHitHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover))
        .disabled(!enabled)
        .fixedSize()
    }

    private func quietLine(_ text: String) -> some View {
        Text(text).font(DesignTokens.Typography.label.weight(.regular)).modifier(HoverBrightenedText())
            .frame(maxWidth: .infinity, minHeight: ActivityMetrics.minHitHeight, alignment: .leading)
            .contentShape(Rectangle())
    }
}

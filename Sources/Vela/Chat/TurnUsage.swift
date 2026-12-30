import AgentCore
import AppKit
import Combine
import Session
import StatusSurface
import SwiftUI

/// 本轮用量(ADR-0059 第二批b):跑完的一轮,最后那条回复旁边出一粒「输入 86K · 输出 3K」,点开一张明细。
/// 数据是折算挂在回复行上的一轮合计(`TurnSummary`);这里只管写成人话、画出来、浮在列表上。
/// 点开着哪一条记在 `TurnUsageDetail`(单放一个文件:这个文件引了 AgentCore,它的 `Observation` 类型会遮住同名系统模块)

/// 文案:那一粒写什么、明细里一行行写什么。数目照 `TokenCount.short`(全应用只有这一种写法)
enum TurnUsageText {
    struct Row: Equatable {
        let label: String
        let value: String
    }

    /// 那一粒:「输入 86K · 输出 3K」。这一轮没有用量(有一次调用没回报)就不出,返回 nil
    static func pill(_ summary: TurnSummary) -> String? {
        guard let usage = summary.usage else { return nil }
        return "输入 \(TokenCount.short(usage.input)) · 输出 \(TokenCount.short(usage.output))"
    }

    /// 明细:模型与思考强度、输入(缓存占比)、输出(思考)、用时与调用次数(重试)、约占上下文几成。没有的不列
    static func detail(_ summary: TurnSummary, contextWindow: Int?) -> [Row] {
        var rows: [Row] = []
        if let model = summary.model {
            let effort = summary.effort.map { "思考 " + ComposerCommands.effortLabel($0) }
            rows.append(Row(label: "模型", value: [model, effort].compactMap(\.self).joined(separator: " · ")))
        }
        if let usage = summary.usage {
            rows.append(Row(label: "输入", value: count(usage.input, cached: usage.cachedInput)))
            rows.append(Row(label: "输出", value: count(usage.output, reasoning: usage.reasoningOutput)))
        }
        if summary.calls > 0 {
            var parts = [summary.durationMs.map { ChatTurns.worked(TimeInterval($0) / 1000) }, "\(summary.calls) 次调用"].compactMap(\.self)
            if summary.retries > 0 { parts.append("重试 \(summary.retries) 次") }
            rows.append(Row(label: "用时", value: parts.joined(separator: " · ")))
        }
        if let usage = summary.usage, let contextWindow, contextWindow > 0 {
            let percent = Int((Double(usage.input) / Double(contextWindow) * 100).rounded())
            rows.append(Row(label: "上下文", value: "约占 \(percent)%"))
        }
        return rows
    }

    /// 「86K(缓存 72%)」:缓存占比 = cachedInput / input,取整到百分数;没回报缓存、或输入为 0 除不出来,不写括号
    /// (与任务卡那一行、顶栏那一个同一个算法)
    private static func count(_ value: Int, cached: Int? = nil, reasoning: Int? = nil) -> String {
        let base = TokenCount.short(value)
        if let cached, value > 0 {
            return "\(base)(缓存 \(Int((Double(cached) / Double(value) * 100).rounded()))%)"
        }
        if let reasoning, reasoning > 0 { return "\(base)(思考 \(TokenCount.short(reasoning)))" }
        return base
    }
}

/// 回复旁边那一粒:说明文字的灰,悬停与点开着时提到主色;点了开合明细。不进键盘焦点(理由同复制按钮)
struct TurnUsagePill: View {
    let messageID: Int
    let summary: TurnSummary
    let detail: TurnUsageDetail

    @State private var hovering = false

    private var isOpen: Bool { detail.openID == messageID }

    var body: some View {
        let text = TurnUsageText.pill(summary) ?? ""
        Button { detail.toggle(messageID) } label: {
            Text(text)
                .font(DesignTokens.Typography.caption.monospacedDigit())
                .foregroundStyle(isOpen || hovering ? SurfaceColors.text : SurfaceColors.secondaryText)
                .frame(minHeight: ActivityMetrics.minHitHeight) // 点击区 20 点高,字居中;叠到附注那一行上时往上让 3 点
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("本轮用量,点开看明细")
        .accessibilityLabel("本轮用量," + text.replacingOccurrences(of: " · ", with: ","))
        .accessibilityHint(isOpen ? "收起明细" : "点开明细")
        .onHover { hovering = $0 }
        // 点开着时把这一粒的位置报上去:明细浮层按它摆(与输入卡片弹出的下拉单同一个办法)
        .anchorPreference(key: TurnUsageAnchorKey.self, value: .bounds) { isOpen ? $0 : nil }
    }
}

/// 明细卡:浮在玻璃上的第二层卡,一行「说明 + 值」
struct TurnUsageDetailCard: View {
    let rows: [TurnUsageText.Row]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                    Text(row.label)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(SurfaceColors.secondaryText)
                        .frame(width: Self.labelWidth, alignment: .leading)
                    Text(row.value).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
                }
            }
        }
        .padding(DesignTokens.Spacing.md)
        .fixedSize()
        .clipShape(RaisedGlassCard.shape)
        .modifier(RaisedGlassCard())
        .contentShape(RaisedGlassCard.shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("本轮用量明细")
    }

    /// 说明那一列的宽:四行的说明(「上下文」三个字)都放得下,值才对得齐
    private static let labelWidth: CGFloat = 40
}

/// 明细浮在哪:盖在消息列表之上,浮在那一粒下面、左缘对齐;下面放不下(快到输入卡片了)就翻到那一粒上面。
/// 点别处、Esc、窗口不再是 key 时收起;那一粒不在了(换了一场对话、行没了)也收起
struct TurnUsageDetailLayer: View {
    let anchor: Anchor<CGRect>?
    /// 输入卡片在窗口里的位置:明细不压到它上面
    let inputCard: Anchor<CGRect>?
    let rows: [TurnUsageText.Row]
    let detail: TurnUsageDetail

    @State private var keys = SelectorMenuKeys()
    @State private var cardHeight: CGFloat = 0

    var body: some View {
        // 读一下开合:它一变这一层跟着重算,下面盯着它的 onChange 才换得到按键监视器
        let open = detail.openID
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // 接「点别处」的那一层只铺到输入卡片的上沿:点输入框照常挪光标、打字,不被这一下吃掉
                if open != nil, anchor != nil {
                    let inputTop = inputCard.map { proxy[$0].minY } ?? proxy.size.height
                    Color.clear.frame(maxWidth: .infinity).frame(height: max(0, inputTop)).contentShape(Rectangle())
                        .onTapGesture { detail.close() }
                }
                if open != nil, let anchor {
                    let frame = proxy[anchor]
                    let inputTop = inputCard.map { proxy[$0].minY } ?? proxy.size.height
                    let below = frame.maxY + ComposerPopup.gap
                    let card = TurnUsageDetailCard(rows: rows)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { cardHeight = $0 }
                    if below + cardHeight <= inputTop {
                        card.padding(.leading, frame.minX).padding(.top, below)
                    } else {
                        card.padding(.leading, frame.minX).padding(.top, max(0, frame.minY - ComposerPopup.gap - cardHeight))
                    }
                }
            }
        }
        .onChange(of: detail.openID) { _, id in
            // 开着时只接管 Esc(收起明细);别的键回 false 照常放行,输入框里的回车、上下键不受影响
            if id != nil {
                keys.install { action in
                    guard action == .close else { return false }
                    detail.close()
                    return true
                }
            } else {
                keys.remove()
            }
        }
        .onChange(of: anchor == nil) { _, gone in if gone { detail.close() } }
        .onDisappear { keys.remove() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in detail.close() }
    }
}

/// 点开着的那一粒在窗口里的位置:明细浮层按它定位
struct TurnUsageAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

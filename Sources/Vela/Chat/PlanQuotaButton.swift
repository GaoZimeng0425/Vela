import Foundation
import Provider
import StatusSurface
import SwiftUI

/// Coding Plan 额度的写法:顶栏上全的、挤的,读屏的,点开的明细
struct PlanQuotaText: Equatable {
    /// 顶栏上的一段:容量条填到哪(nil = 不画条)与后面的字
    struct Piece: Equatable {
        let fraction: Double?
        let text: String
    }

    /// 明细里的一项
    struct Row: Equatable {
        let title: String
        let value: String
        let fraction: Double
        let note: String
    }

    let full: [Piece]
    /// 挤不下时
    let compact: Piece
    let spoken: String
    let isUsedUp: Bool
    /// 明细的标题:「智谱 Coding Plan · Pro」
    let title: String
    /// 空的 = 没查到
    let rows: [Row]

    init(_ reading: PlanQuotaMonitor.Reading, now: Date) {
        guard case .quota(let quota) = reading else {
            compact = Piece(fraction: nil, text: "额度查不到")
            full = [compact]
            spoken = "智谱 Coding Plan 的额度没查到"
            isUsedUp = false
            title = "智谱 Coding Plan"
            rows = []
            return
        }
        // 用完了几个,写最晚恢复的那个:它恢复了才真能用
        let blocking = quota.windows.filter(\.isUsedUp).max { ($0.resetsAt ?? .distantPast) < ($1.resetsAt ?? .distantPast) }
        isUsedUp = blocking != nil
        if let blocking {
            let back = blocking.resetsAt.map { " · \(Self.clock($0, now: now)) 恢复" } ?? ""
            full = [Piece(fraction: 1, text: "\(blocking.span.title)额度用完" + back)]
            compact = Piece(fraction: 1, text: "额度用完")
        } else {
            full = quota.windows.map { Piece(fraction: Double($0.usedPercent) / 100, text: "\($0.span.title) \($0.usedPercent)%") }
            let most = quota.windows.map(\.usedPercent).max() ?? 0
            compact = Piece(fraction: Double(most) / 100, text: "额度 \(most)%")
        }
        title = "智谱 Coding Plan" + (quota.level.map { " · \($0.capitalized)" } ?? "")
        let windows = quota.windows.map {
            Row(title: $0.span.title, value: "已用 \($0.usedPercent)%", fraction: Double($0.usedPercent) / 100,
                note: Self.reset($0.resetsAt, now: now))
        }
        spoken = "智谱 Coding Plan 额度:" + windows.map { "\($0.title)\($0.value),\($0.note)" }.joined(separator: ";")
        rows = windows + (quota.tools.map {
            [Row(title: "联网工具(每月)", value: "\($0.used) / \($0.limit) 次", fraction: min(1, Double($0.used) / Double($0.limit)),
                 note: Self.reset($0.resetsAt, now: now))]
        } ?? [])
    }

    /// 「17:40 重置,还有 3 时 20 分」
    private static func reset(_ date: Date?, now: Date) -> String {
        guard let date else { return "下次用起开始计时" }
        let minutes = (date.timeIntervalSince(now) / 60).rounded(.up)
        return "\(clock(date, now: now)) 重置" + (minutes > 0 ? ",还有 \(ChatTurns.worked(minutes * 60))" : "")
    }

    /// 当天的只写几点几分
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return calendar.isDate(date, inSameDayAs: now) ? time : "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 \(time)"
    }
}

/// 顶栏上 Coding Plan 的额度(docs/design/chat-window.md「顶栏」):容量条加百分比,点一下开合明细,打开时顺手再查一次。
/// 挤不下时换短写法,再去掉条,再不行就不出
struct PlanQuotaButton: View {
    let monitor: PlanQuotaMonitor
    @Binding var isOpen: Bool

    var body: some View {
        if let reading = monitor.reading {
            let text = PlanQuotaText(reading, now: Date())
            ViewThatFits(in: .horizontal) {
                button(text.full, text)
                button([text.compact], text)
                button([.init(fraction: nil, text: text.compact.text)], text, inset: DesignTokens.Spacing.xs)
                Color.clear.frame(width: 0, height: 0)
            }
            // 开着时把这一粒的位置报上去:明细按它摆
            .anchorPreference(key: PlanQuotaAnchorKey.self, value: .bounds) { isOpen ? $0 : nil }
        }
    }

    private func button(_ pieces: [PlanQuotaText.Piece], _ text: PlanQuotaText, inset: CGFloat = DesignTokens.Spacing.sm) -> some View {
        Button {
            isOpen.toggle()
            if isOpen { Task { await monitor.refresh() } }
        } label: {
            HStack(spacing: DesignTokens.Spacing.md) {
                ForEach(pieces, id: \.text) { piece in
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if let fraction = piece.fraction { Gauge(value: fraction) { EmptyView() }.gaugeStyle(CapacityBarStyle()) }
                        Text(piece.text)
                    }
                }
            }
            .font(DesignTokens.Typography.label.monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, inset)
            .frame(height: ChatView.iconButtonHit) // 与置顶同高,不撑高顶栏
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(isOn: isOpen))
        .foregroundStyle(text.isUsedUp ? SurfaceColors.text : SurfaceColors.secondaryText)
        .help("套餐额度,点开看明细")
        .accessibilityLabel(text.spoken)
        .accessibilityHint(isOpen ? "收起明细" : "点开明细")
    }
}

/// 额度的明细:每项一条容量条,写用了多少、几点重置、还有多久
struct PlanQuotaDetailCard: View {
    let text: PlanQuotaText

    private static let width: CGFloat = 232

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text(text.title).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
            if text.rows.isEmpty {
                Text("额度没查到,1 分钟后再查。\n不影响对话。").font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
            }
            ForEach(text.rows, id: \.title) { row in
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    HStack {
                        Text(row.title)
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Text(row.value).monospacedDigit()
                    }
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(SurfaceColors.text)
                    Gauge(value: row.fraction) { EmptyView() }.gaugeStyle(CapacityBarStyle(width: Self.width)).accessibilityHidden(true)
                    Text(row.note).font(DesignTokens.Typography.caption.monospacedDigit()).foregroundStyle(SurfaceColors.secondaryText)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: Self.width, alignment: .leading)
        .padding(DesignTokens.Spacing.lg)
        .clipShape(RaisedGlassCard.shape)
        .modifier(RaisedGlassCard())
        .contentShape(RaisedGlassCard.shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("套餐额度明细")
    }
}

/// 把明细挂到对话窗口内容上:开着才有这一层;「还有多久」每分钟走一格
struct PlanQuotaDetailHookup: ViewModifier {
    let monitor: PlanQuotaMonitor?
    @Binding var isOpen: Bool

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(PlanQuotaAnchorKey.self) { anchor in
            if isOpen, let anchor, let reading = monitor?.reading {
                ChatDetailLayer(anchor: anchor, close: { isOpen = false }, card: {
                    TimelineView(.everyMinute) { _ in PlanQuotaDetailCard(text: PlanQuotaText(reading, now: Date())) }
                })
            }
        }
    }
}

/// 点开着的那一粒在窗口里的位置
private struct PlanQuotaAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

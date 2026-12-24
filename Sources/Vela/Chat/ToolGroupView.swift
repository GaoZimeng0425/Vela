import Session
import StatusSurface
import SwiftUI

/// 过程里连着的一串工具调用(照 ZCode):组头一行,点开才见每一行,左边一条竖线串着。
/// 没闭合(还会接着长)时组头写最近一步,闭合后换成统计。箭头平时不露,指针移上去或展开时才出来,位置一直留着
struct ToolGroup<Row: View>: View {
    let messages: [ChatFeed.Message]
    let closed: Bool
    let open: Bool
    let toggle: () -> Void
    @ViewBuilder let row: (ChatFeed.Message) -> Row
    @State private var hovering = false

    var body: some View {
        let latest = closed ? nil : ChatToolGroups.latest(in: messages).flatMap { ActivityText(tool: $0.kind) }
        let stats = ActivityStats(messages.compactMap { ActivityText(tool: $0.kind) }, running: !closed)
        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
            DisclosureButton(toggle: toggle) {
                // 组头只有内容那么宽(照 ZCode),箭头紧跟在文字后面
                ActivityRow(symbol: latest?.symbol ?? stats.symbol) {
                    if let latest {
                        SweepingText(text: latest.action, isOn: latest.phase == .running).fontWeight(.medium).layoutPriority(1)
                        if !latest.detail.isEmpty {
                            Text(latest.detail).opacity(ActivityMetrics.detailOpacity).truncationMode(.tail).help(latest.detail)
                        }
                    } else {
                        Text(stats.text).fontWeight(.medium).truncationMode(.tail).help(stats.text)
                    }
                    DisclosureChevron(open: open).opacity(open || hovering ? 1 : 0)
                }
                .font(DesignTokens.Typography.body)
                // 悬停时字提到主色,与轮的组头(HoverBrightenedText)同一个视觉与时长;箭头也要跟着 hovering 走,所以这里自己留状态、没用那个修饰符
                .foregroundStyle(hovering ? Color.primary : SurfaceColors.secondaryText)
                .microInteractionAnimation(value: hovering)
                .contentShape(Rectangle())
            }
            .onHover { hovering = $0 }
            .accessibilityLabel(ChatToolGroups.spoken(latest?.line ?? stats.text, closed: closed, open: open))
            if open {
                VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
                    ForEach(messages) { message in row(message).id(message.id) }
                }
                .modifier(ActivityRail())
                .transition(.opacity)
            }
        }
    }
}

/// 子行:缩进到组头的文字底下,左边一条细线对着组头图标的中线
struct ActivityRail: ViewModifier {
    private static let width: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, ActivityMetrics.childInset)
            .overlay(alignment: .leading) {
                Rectangle().fill(SurfaceColors.edge).frame(width: Self.width)
                    .padding(.leading, (ActivityMetrics.iconSlot - Self.width) / 2)
            }
    }
}

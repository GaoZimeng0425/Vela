import Session
import StatusSurface
import SwiftUI

/// 过程里连着的一串工具调用(照 ZCode):组头一行,点开才见每一行,左边一条竖线串着。
/// 没闭合(还会接着长)时组头写最近一步在做什么、图标转圈;闭合后换成统计。箭头平时不露,指针移上去或展开时才出来
struct ToolGroup: View {
    let messages: [ChatFeed.Message]
    let categories: [ChatToolCategory]
    let closed: Bool
    let open: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        let header = ChatToolGroups.header(of: messages, categories: categories, closed: closed)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                // 组头只有内容那么宽(照 ZCode),箭头紧跟在文字后面
                HStack(spacing: 8) {
                    Group {
                        if closed {
                            Image(systemName: ChatToolCategory.symbol(for: categories)).font(DesignTokens.Typography.iconSm)
                        } else {
                            ActivityIcon(state: .running)
                        }
                    }
                    .frame(width: 16)
                    Text(header)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(header)
                    Image(systemName: "chevron.right")
                        .font(DesignTokens.Typography.iconXs)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .opacity(open || hovering ? 1 : 0)
                }
                .font(DesignTokens.Typography.body)
                // 悬停时字亮一档,与轮的组头(HoverBrightenedText)同一个视觉与时长;箭头也要跟着 hovering 走,所以这里自己留状态、没用那个修饰符
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .microInteractionAnimation(value: hovering)
                .frame(minHeight: ActivityMetrics.minHitHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(Self.spoken(header, closed: closed, open: open))
            if open {
                HStack(alignment: .top, spacing: 0) {
                    Rectangle().fill(DesignTokens.Colors.Glass.edge).frame(width: 1)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(messages) { message in
                            ToolLine(kind: message.kind).id(message.id)
                        }
                    }
                    .padding(.leading, 12)
                }
                .padding(.leading, 7)
                .padding(.top, 8)
            }
        }
        .stateChangeAnimation(value: open)
    }

    /// 读屏念的组头:写着什么、还在不在做、展开没有
    static func spoken(_ header: String, closed: Bool, open: Bool) -> String {
        "\(header),\(closed ? "已结束" : "进行中"),\(open ? "已展开" : "已收起")"
    }
}

/// 主 Agent 的一次工具调用:一张紧凑的浅底小卡,里面是一行(见 ActivityLine)。点不开,没有悬停
struct ToolLine: View {
    let kind: ChatFeed.Kind

    var body: some View {
        if let text = ActivityText(tool: kind) {
            ActivityLine(text: text)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(DesignTokens.Colors.fill))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text.spoken(expanded: nil))
        }
    }
}

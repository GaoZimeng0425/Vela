import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 回复里的块怎么画(markdown 主题 `ChatStyle.replyTheme` 挂的那几个),加气泡的底与进行中的三个点。
/// 从 ChatView.swift 拆出来的(那个文件过了 500 行,ADR-0059 第二批);主题与输入卡片还在那边

/// 回复里的一段
struct ReplyParagraph: View {
    let block: BlockConfiguration

    var body: some View {
        ReplyInline(plain: block.label, markdown: block.content.renderMarkdown())
            .fixedSize(horizontal: false, vertical: true)
            .relativeLineSpacing(.em(ChatStyle.lineSpacing))
            .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里列表的一条:条与条隔得比行与行略开
struct ReplyListItem: View {
    let label: BlockConfiguration.Label

    var body: some View { label.markdownMargin(top: .em(0.5)) }
}

/// 回复里表格的一格:头一行半粗。留白同 GitHub 主题
struct ReplyTableCell: View {
    let cell: TableCellConfiguration

    var body: some View {
        ReplyInline(plain: cell.label, markdown: cell.content.renderMarkdown(), weight: cell.row == 0 ? .semibold : .regular)
            .markdownTextStyle { if cell.row == 0 { FontWeight(.semibold) } }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 6)
            .padding(.horizontal, 13)
            .relativeLineSpacing(.em(0.25))
    }
}

/// 回复里的标题:字重半粗;一、二级下面加一道线,六级压暗一档(GitHub 主题给它的是一块发灰的写死颜色,
/// 卡片上看不清)。行距与上下留白同 GitHub 主题。
struct ReplyHeading: View {
    let block: BlockConfiguration
    let level: Int
    private var tint: Color { level == 6 ? SurfaceColors.secondaryText : .primary }
    private var ruled: Bool { level <= 2 }

    var body: some View {
        let scale = ChatStyle.headingScale(level)
        VStack(alignment: .leading, spacing: 0) {
            ReplyInline(plain: block.label, markdown: block.content.renderMarkdown(),
                        size: DesignTokens.Typography.bodySize * scale, weight: .semibold)
                .foregroundStyle(tint)
                .relativePadding(.bottom, length: .em(0.3))
                .relativeLineSpacing(.em(0.125))
                .markdownMargin(top: 24, bottom: 16)
                .markdownTextStyle {
                    FontWeight(.semibold)
                    FontSize(.em(scale))
                    ForegroundColor(tint)
                }
            if ruled { Divider().overlay(SurfaceColors.edge) }
        }
    }
}

/// 回复里任务列表的勾选框:颜色跟着正文走
struct ReplyTaskMarker: View {
    let isCompleted: Bool

    var body: some View {
        Image(systemName: isCompleted ? "checkmark.square.fill" : "square")
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(SurfaceColors.secondaryText)
            .imageScale(.small)
            .relativeFrame(minWidth: .em(1.5), alignment: .trailing)
    }
}

/// 回复里的引用:左侧一道竖条(一粒胶囊)
struct ReplyQuote: View {
    let label: BlockConfiguration.Label

    var body: some View {
        HStack(spacing: 0) {
            Capsule()
                .fill(SurfaceColors.fillEmphasis)
                .relativeFrame(width: .em(0.2))
            label
                .markdownTextStyle { ForegroundColor(SurfaceColors.secondaryText) }
                .foregroundStyle(SurfaceColors.secondaryText) // 带代码、链接的段落自己拼字,跟外层的字色
                .relativePadding(.horizontal, length: .em(1))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 回复里的代码块:圆角浅底,长了横向滚动。停到块上时右上角浮出一枚复制,只复制代码本身
/// (不带 ```;ADR-0059 第一批)
struct ReplyCodeBlock: View {
    let label: CodeBlockConfiguration.Label
    /// 代码原文,复制按钮只复制它
    var content: String
    /// 停到块上:复制按钮才浮出。状态记在块自己的视图里
    @State private var hovering = false

    var body: some View {
        ScrollView(.horizontal) {
            label
                .fixedSize(horizontal: false, vertical: true)
                .relativeLineSpacing(.em(0.225))
                .markdownTextStyle {
                    FontFamilyVariant(.monospaced)
                    FontSize(DesignTokens.Typography.monoSize)
                }
                .padding(12)
        }
        .scrollFade(.horizontal)
        .background(SurfaceColors.fillHover) // 与行内代码同一档底
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        .markdownMargin(top: 0, bottom: 16)
        .overlay(alignment: .topTrailing) {
            if hovering {
                CodeBlockCopyButton(code: content)
                    .padding(DesignTokens.Spacing.xs)
                    .transition(.opacity)
            }
        }
        .microInteractionAnimation(value: hovering)
        .onHover { hovering = $0 }
    }
}

/// 回复里的表格:细线边框、隔行浅底
struct ReplyTable: View {
    let label: BlockConfiguration.Label

    var body: some View {
        label
            .fixedSize(horizontal: false, vertical: true)
            .markdownTableBorderStyle(.init(color: SurfaceColors.edge))
            // 隔行同色:隔行的两档收成一档,行与行靠边框分;这个接口只有「隔行」一种写法
            .markdownTableBackgroundStyle(.alternatingRows(SurfaceColors.fill, SurfaceColors.fill))
            .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的分隔线:一道细线(GitHub 主题这里是一根粗横条,气泡里太重),与标题下的线一致
struct ReplyRule: View {
    var body: some View {
        Divider()
            .overlay(SurfaceColors.edge)
            .markdownMargin(top: 24, bottom: 24)
    }
}

/// 消息气泡的底:填充的圆角块加一圈细边(叠在玻璃卡片上,像又叠了一层玻璃)。
struct ChatBubble: View {
    let fill: Color

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            .fill(fill)
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(SurfaceColors.edge, lineWidth: 1))
    }
}

/// 进行中:三个跳动的小点,与回复的左缘对齐。
struct TypingIndicator: View {
    // 系统开了「减少动态效果」:三个点不跳,静态地亮着(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 亮着的那个点多久换一个
    private static let beat: TimeInterval = 0.3

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if reduceMotion {
                    dots(lit: [0, 1, 2])
                } else {
                    OnScreenTimeline(interval: Self.beat) { date in
                        dots(lit: [Int((date.timeIntervalSinceReferenceDate / Self.beat).rounded()) % 3])
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("进行中")
            Spacer(minLength: 0)
        }
    }

    /// `lit` 是此刻亮着的那些点的序号
    private func dots(lit: [Int]) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                // 三个点的两档明暗:动画的相位,静态时三个都取实的那档;不在填充的刻度里(DESIGN.md 没给这处令牌)
                Circle()
                    .fill(SurfaceColors.text.opacity(lit.contains(index) ? 0.75 : 0.30))
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.vertical, 11)
    }
}

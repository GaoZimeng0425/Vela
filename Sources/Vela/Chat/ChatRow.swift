import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 一条消息的排版(气泡、附注那一行与它的动作),从 ChatView.swift 拆出来的(那个文件过了 500 行,ADR-0059 第二批)。
/// 两边都是气泡——用户的话靠右(气泡里的字逐行靠左),助手回复靠左;工具调用是卡片,提示弱化。
struct ChatRow: View {
    let kind: ChatFeed.Kind
    /// 插队标记(ADR-0024 4.7 第 2 条):待处理 / 未处理;启动期入口攒着的:待发送
    var mark: ChatFeed.InputMark?
    /// 写在下面的时刻;不写的为 nil
    var time: Date?
    /// 正在流式写入:先用纯文本(每个增量都重新解析 markdown 太重),完整回复到来再渲染
    var isDraft = false
    /// 被打断的半句回复:下面标「已打断」(ADR-0059 第二批)
    var interrupted = false
    var days: DayClock = .shared
    /// 用户这句话带的附件,排在气泡上方
    var attachments: [MessageAttachmentDisplay] = []
    /// 这条消息的动作(第一批只有复制,ADR-0059);别的行不给。给动作的行才出本轮用量那一粒
    var actions: MessageActions?
    /// 一轮的合计(ADR-0059 第二批b):只在这一轮最后一条回复行上有;有用量才出那一粒
    var turn: TurnSummary?
    var messageID = 0
    /// 点开着哪一条的明细(窗口一份);不给就不出那一粒
    var usageDetail: TurnUsageDetail?

    /// 鼠标停在这条消息上(整行都算):动作才亮。状态记在这一行自己的视图里,不进 ChatView 的状态
    @State private var hovering = false
    /// 附注那一行的宽:复制按钮挂在时间之后隔 8pt,量出来才知道挂在哪儿
    @State private var footnoteWidth: CGFloat = 0
    /// 本轮用量那一粒的宽:复制按钮挂在它后面
    @State private var pillWidth: CGFloat = 0

    var body: some View {
        switch kind {
        case .user(let text, let source):
            UserMessageRow(text: text, source: source, attachments: attachments, mark: mark, time: time, days: days, actions: actions)
        case .assistant(let text) where isDraft:
            assistantBubble(
                Text(text)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(SurfaceColors.secondaryText))
        case .assistant(let text):
            // 右键整条消息出系统菜单,里面是这一条的全部动作;选中文字时照旧是系统的编辑菜单。正在写的回复没有动作,也不挂菜单
            assistantBubble(
                Markdown(text)
                    .markdownTheme(ChatStyle.replyTheme)
                    // 不加载任何图片:回复可能被屏幕内容诱导出带外传数据的图片地址,一渲染就会联网
                    .markdownImageProvider(NoImageProvider())
                    .markdownInlineImageProvider(NoInlineImageProvider())
                    .textSelection(.enabled))
                .contextMenu { messageMenu }
        case .tool, .task:
            EmptyView() // 工具行与任务卡在列表那一层直接画(见 row(_:))
        case .eventLabel(let title, let source):
            HStack(alignment: .lastTextBaseline, spacing: 0) {
                Label("\(source.labelName) · \(title)", systemImage: Self.icon(for: source))
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .lineLimit(2)
                // 时间接在标题后面,「未处理」再接在时间后面:它出现时前面的不挪
                if let time {
                    FootnoteDot().footnoteStyle()
                    Text(days.label(time)).footnoteStyle()
                }
                if let mark, mark == .unprocessed {
                    FootnoteDot().footnoteStyle()
                    MessageMark(mark: mark).footnoteStyle()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        case .notice(let text):
            Text(text)
                .font(DesignTokens.Typography.bodyStrong)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    private static func icon(for source: ChatFeed.Source) -> String {
        switch source {
        case .voice: "mic.fill"
        case .text: "keyboard"
        case .phone: "iphone"
        case .webhook: "link"
        case .schedule: "clock"
        case .plugin: "puzzlepiece.extension"
        case .task: "checklist"
        }
    }

    /// 复制按钮此刻亮不亮:给了动作,而且悬停着或常显(最后一条写完的)。正在写的回复没有
    private var showsActions: Bool {
        guard let actions, !isDraft, time != nil else { return false }
        return actions.pinned || hovering
    }

    /// 复制整条消息:回复是 Markdown 原文加富文本两种口味,一起放进剪贴板(ADR-0059 第一批)
    private func copyMessage() {
        guard let actions, let payload = MessageCopy.payload(for: kind) else { return }
        actions.write(payload.plain, payload.rich)
    }

    /// 这一条的菜单:复制,加上接了的几样(ADR-0059 第三批)。右键与「⋯」里是同一份
    @ViewBuilder
    private var messageMenu: some View {
        Button { copyMessage() } label: { Label("复制", systemImage: "doc.on.doc") }
        if let actions {
            if let refill = actions.refill { Button(action: refill) { Label("填回输入框", systemImage: "square.and.pencil") } }
            if let again = actions.answerAgain { Button(action: again) { Label("再答一遍", systemImage: "arrow.clockwise") } }
            if let speak = actions.speak { Button(action: speak) { Label("朗读这条", systemImage: "speaker.wave.2") } }
            if let show = actions.showRecord { Button(action: show) { Label("在会话记录中查看", systemImage: "doc.text.magnifyingglass") } }
            if let fork = actions.fork { Button(action: fork) { Label("从这里另开一条对话", systemImage: "arrow.triangle.branch") } }
        }
    }

    /// 「⋯」出不出:动作亮着(悬停或常显),而且除了复制还有别的
    private var showsMore: Bool { showsActions && actions?.hasMore == true }

    /// 助手一侧的气泡:靠左,内容短就贴着内容,长了最宽到给对侧留出空当为止;时间在下面靠左,没写完先占着位置
    private func assistantBubble(_ content: some View) -> some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                content
                    .padding(.horizontal, ChatStyle.bubbleInset)
                    .padding(.vertical, ChatStyle.bubbleVerticalInset)
                    .background(ChatBubble(fill: SurfaceColors.fill))
                if isDraft {
                    MessageFootnote.placeholder
                } else if time != nil {
                    MessageFootnote(interrupted: interrupted, time: time, days: days)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { footnoteWidth = $0 }
                }
            }
            Spacer(minLength: ChatStyle.sideGap)
        }
        .accessibilityElement(children: .combine)
        // 本轮用量那一粒、复制按钮与「⋯」都挂在「念成一项」的范围外(overlay 在 combine 之后接,不属于里面):读屏把它们单独挪到、单独按。
        // 都叠在行的外侧、附注那一行之后依次隔开(ADR-0059「动手前定下的几条」第 8 条:动作在时间与用量之后),
        // 上下各超出约 3 点,出与不出这一行的高度不变
        .overlay(alignment: .bottomLeading) { usagePill }
        .overlay(alignment: .bottomLeading) {
            if showsActions {
                CopyActionButton { copyMessage() }
                    .offset(x: copyX, y: MessageActions.overhang)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if showsMore {
                MessageMoreMenu { messageMenu }
                    .offset(x: copyX + ActivityMetrics.minHitHeight + DesignTokens.Spacing.xs, y: MessageActions.overhang)
            }
        }
        .onHover { hovering = $0 }
    }

    /// 复制按钮离附注那一行多远:隔 8pt,有本轮用量那一粒时再让开它
    private var copyX: CGFloat {
        footnoteWidth + DesignTokens.Spacing.sm + (showsPill ? pillWidth + DesignTokens.Spacing.sm : 0)
    }

    /// 本轮用量那一粒出不出现:写完的回复、这一轮带用量(ADR-0059 第二批b),亮法与复制按钮同一套——
    /// 停上去、列表里最后一条写完的常显;点开着明细的那一条也亮着,不然明细浮着、入口没了
    private var showsPill: Bool {
        guard !isDraft, time != nil, usageDetail != nil, turn?.usage != nil else { return false }
        return showsActions || usageDetail?.openID == messageID
    }

    @ViewBuilder
    private var usagePill: some View {
        if showsPill, let turn, let usageDetail {
            TurnUsagePill(messageID: messageID, summary: turn, detail: usageDetail)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { pillWidth = $0 }
                .offset(x: footnoteWidth + DesignTokens.Spacing.sm, y: -MessageActions.overhang)
        }
    }
}

/// 不加载图片(块级):不联网。
private struct NoImageProvider: ImageProvider {
    func makeImage(url: URL?) -> some View { EmptyView() }
}

/// 不加载图片(行内):不联网。
private struct NoInlineImageProvider: InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image { throw CancellationError() }
}

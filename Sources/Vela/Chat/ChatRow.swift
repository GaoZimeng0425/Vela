import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 一条消息的排版(正文、附注那一行与它的动作),从 ChatView.swift 拆出来的(那个文件过了 500 行,ADR-0059 第二批)。
/// 用户的话是靠右的气泡(气泡里的字逐行靠左);助手回复没有底,占满整行;工具调用是卡片,提示弱化。
struct ChatRow: View {
    let kind: ChatFeed.Kind
    /// 插队标记(ADR-0024 4.7 第 2 条):待处理 / 未处理;启动期入口攒着的:待发送
    var mark: ChatFeed.InputMark?
    /// 写在下面的时刻;不写的为 nil
    var time: Date?
    /// 正在流式写入:边写边排(见 StreamingReply)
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
    /// 提示行点开的文件
    var opens: URL?

    /// 鼠标停在这条消息上(整行都算):动作才亮。状态记在这一行自己的视图里,不进 ChatView 的状态
    @State private var hovering = false
    /// 附注那一行多大:动作挂在它后面、与它竖向居中,量出来才知道挂在哪儿
    @State private var footnote: CGSize = .zero

    var body: some View {
        switch kind {
        case .user(let text, let source):
            UserMessageRow(text: text, source: source, attachments: attachments, mark: mark, time: time, days: days, actions: actions)
        case .assistant(let text) where isDraft:
            reply(StreamingReply(text: text))
        case .assistant(let text):
            // 右键整条消息出系统菜单,里面是这一条的全部动作;选中文字时照旧是系统的编辑菜单。正在写的回复没有动作,也不挂菜单
            reply(ReplyMarkdown(text: text).textSelection(.enabled))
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
            notice(text)
                .font(DesignTokens.Typography.bodyStrong)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    @ViewBuilder private func notice(_ text: String) -> some View {
        if let opens {
            Button { Reveal.open(opens) } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(text)
                    Image(systemName: "arrow.up.right").accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开那天的小结")
        } else {
            Text(text)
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

    /// 右键菜单:复制,加上「⋯」里的那几样
    @ViewBuilder
    private var messageMenu: some View {
        Button { copyMessage() } label: { Label("复制", systemImage: "doc.on.doc") }
        moreActions
    }

    /// 「⋯」里的:复制以外接了的几样(ADR-0059 第三批)。复制按钮就在它旁边,这里不再放一份
    @ViewBuilder
    private var moreActions: some View {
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

    /// 回复:没有底,占满整行;时间在下面靠左,没写完先占着位置
    private func reply(_ content: some View) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            content
            if isDraft {
                MessageFootnote.placeholder
            } else if time != nil {
                MessageFootnote(interrupted: interrupted, time: time, days: days)
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { footnote = $0 }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        // 本轮用量那一粒、复制按钮与「⋯」都挂在「念成一项」的范围外(overlay 在 combine 之后接,不属于里面):读屏把它们单独挪到、单独按。
        // 接在附注那一行之后(ADR-0059「动手前定下的几条」第 8 条:动作在时间与用量之后)
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                usagePill
                if showsActions {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        CopyActionButton { copyMessage() }
                        if showsMore { MoreMenu(inline: true) { moreActions } }
                    }
                }
            }
            .besideFootnote(height: footnote.height)
            .offset(x: footnote.width + DesignTokens.Spacing.sm)
        }
        .onHover { hovering = $0 }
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
        }
    }
}

/// 一段回复按 Markdown 排出来:写完的与正在写的同一种画法,写完那一下不跳
struct ReplyMarkdown: View {
    let text: String

    var body: some View {
        Markdown(text)
            .markdownTheme(ChatStyle.replyTheme)
            .markdownCodeSyntaxHighlighter(ReplyCodeHighlighter())
            // 不加载任何图片:回复可能被屏幕内容诱导出带外传数据的图片地址,一渲染就会联网
            .markdownImageProvider(NoImageProvider())
            .markdownInlineImageProvider(NoInlineImageProvider())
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

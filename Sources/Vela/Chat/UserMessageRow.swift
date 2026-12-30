import Session
import StatusSurface
import SwiftUI

/// 用户的话:靠右;附件在上、气泡在下,时间与插队标记在最下面。只附了文件没打字的不画空气泡。
/// 复制按钮(ADR-0059 第一批)叠在附注那一行的外侧、标记与时间之前;悬停整条消息才出,
/// 最后一条写完的常显。悬停与否的状态记在这一行自己的视图里,不进 ChatView 的状态
struct UserMessageRow: View {
    let text: String
    let source: ChatFeed.Source
    let attachments: [MessageAttachmentDisplay]
    let mark: ChatFeed.InputMark?
    let time: Date?
    let days: DayClock
    /// 这条消息的动作(第一批只有复制);不给就不出
    var actions: MessageActions?

    /// 鼠标停在这条消息上(整行都算):动作才亮
    @State private var hovering = false
    /// 附注那一行的宽:复制按钮挂在它前面隔 8pt,量出来才知道挂在哪儿
    @State private var footnoteWidth: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: ChatStyle.sideGap)
            VStack(alignment: .trailing, spacing: 4) {
                // 附件各是一项(点得开),不并进下面那一项里
                if !attachments.isEmpty { MessageAttachments(attachments: attachments) }
                VStack(alignment: .trailing, spacing: 4) {
                    if !text.isEmpty { bubble }
                    if showsFootnote {
                        MessageFootnote(mark: mark, source: source, time: time, days: days)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { footnoteWidth = $0 }
                    }
                }
                .accessibilityElement(children: .combine) // 话与下面那一行念成一项
                // 复制按钮与「⋯」挂在「念成一项」的范围外:读屏把它们单独挪到、单独按,不并进消息里。
                // 叠在行的外侧、标记与时间之前,上下各超出约 3 点,出与不出这一行的高度不变
                .overlay(alignment: .bottomTrailing) {
                    if showsActions {
                        CopyActionButton { copy() }
                            .offset(x: -copyX, y: MessageActions.overhang)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsMore {
                        MessageMoreMenu { messageMenu }
                            .offset(x: -(copyX + ActivityMetrics.minHitHeight + DesignTokens.Spacing.xs), y: MessageActions.overhang)
                    }
                }
            }
        }
        .onHover { hovering = $0 }
    }

    /// 附注那一行画不画:语音、手机标来源,标记与时间各有各的理由(与 MessageFootnote 里同一套判据)
    private var showsFootnote: Bool {
        MessageFootnote.tag(of: source) != nil || mark != nil || time != nil
    }

    /// 复制按钮此刻亮不亮:给了动作,而且悬停着或常显(最后一条写完的)
    private var showsActions: Bool {
        guard let actions else { return false }
        return actions.pinned || hovering
    }

    /// 「⋯」出不出:动作亮着,而且除了复制还有别的(填回输入框、在会话记录中查看)
    private var showsMore: Bool { showsActions && actions?.hasMore == true }

    /// 复制按钮离附注那一行多远
    private var copyX: CGFloat { footnoteWidth + DesignTokens.Spacing.sm }

    /// 用户的话只有原话纯文本(ADR-0059 第一批)
    private func copy() {
        guard let actions else { return }
        actions.write(text, nil)
    }

    /// 这一条的菜单:复制,加上接了的填回输入框、在会话记录中查看(ADR-0059 第三批)。右键与「⋯」里是同一份
    @ViewBuilder
    private var messageMenu: some View {
        Button { copy() } label: { Label("复制", systemImage: "doc.on.doc") }
        if let actions {
            if let refill = actions.refill { Button(action: refill) { Label("填回输入框", systemImage: "square.and.pencil") } }
            if let show = actions.showRecord { Button(action: show) { Label("在会话记录中查看", systemImage: "doc.text.magnifyingglass") } }
        }
    }

    /// 话的气泡。右键它出系统菜单,里面是这一条的全部动作;选中文字时照旧是系统的编辑菜单。
    /// 菜单挂在气泡上:只附了文件没打字的话没有气泡、也没有动作,不挂空的
    private var bubble: some View {
        Text(text)
            .font(DesignTokens.Typography.body)
            .multilineTextAlignment(.leading) // 气泡靠右,气泡里的字逐行靠左
            .textSelection(.enabled)
            .padding(.horizontal, ChatStyle.bubbleInset)
            .padding(.vertical, ChatStyle.bubbleVerticalInset)
            .background(ChatBubble(fill: SurfaceColors.fillActive))
            .contextMenu { messageMenu }
    }
}

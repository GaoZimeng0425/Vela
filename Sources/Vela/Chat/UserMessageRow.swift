import Session
import StatusSurface
import SwiftUI

/// 用户的话:靠右;附件在上、气泡在下,时间与插队标记在最下面。只附了文件没打字的不画空气泡
struct UserMessageRow: View {
    let text: String
    let source: ChatFeed.Source
    let attachments: [MessageAttachmentDisplay]
    let mark: ChatFeed.InputMark?
    let time: Date?
    let days: DayClock

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: ChatStyle.sideGap)
            VStack(alignment: .trailing, spacing: 4) {
                // 附件各是一项(点得开),不并进下面那一项里
                if !attachments.isEmpty { MessageAttachments(attachments: attachments) }
                VStack(alignment: .trailing, spacing: 4) {
                    if !text.isEmpty { bubble }
                    if source == .voice || mark != nil || time != nil {
                        MessageFootnote(mark: mark, isVoice: source == .voice, time: time, days: days)
                    }
                }
                .accessibilityElement(children: .combine) // 话与下面那一行念成一项
            }
        }
    }

    private var bubble: some View {
        Text(text)
            .font(DesignTokens.Typography.body)
            .multilineTextAlignment(.leading) // 气泡靠右,气泡里的字逐行靠左
            .textSelection(.enabled)
            .padding(.horizontal, ChatStyle.bubbleInset)
            .padding(.vertical, ChatStyle.bubbleVerticalInset)
            .background(ChatBubble(fill: SurfaceColors.fillActive))
    }
}

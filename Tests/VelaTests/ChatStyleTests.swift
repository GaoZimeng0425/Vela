import MarkdownUI
import Testing
@testable import Vela

/// 对话窗口里助手回复用的 markdown 主题
@MainActor
@Suite("对话窗口样式", .timeLimit(.minutes(1)))
struct ChatStyleTests {
    @Test("回复主题的正文不带整块底色:GitHub 主题原样带一块近黑色,放到暖色卡片上就是一块黑")
    func replyTextHasNoBackground() {
        #expect(ChatStyle.replyTheme.textBackgroundColor == nil)
        #expect(Theme.gitHub.textBackgroundColor != nil)  // 对照:这项检查认得出那块底色
    }
}

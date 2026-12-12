import Foundation
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的语音按钮:识别出的文字进输入框,不直接发出
@MainActor
@Suite("对话窗口语音按钮")
struct ChatWindowVoiceTests {
    @Test("点开录、再点停:识别出的文字接在草稿末尾、输入框拿回焦点,不发给主 Agent")
    func dictationLandsInDraft() async {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        let feed = ChatFeed()
        var sent: [String] = []
        var window: ChatWindowController?
        let voice = ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber("打开日历"), coordinator: coordinator,
                                   onText: { window?.insertDictation($0) }, onError: { feed.addNotice($0) })
        let controller = ChatWindowController(feed: feed, voice: voice) { sent.append($0) }
        window = controller
        controller.input.draft = "帮我"
        let focus = controller.input.focusToken
        voice.toggle()
        #expect(voice.phase == .recording)
        voice.toggle()
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.input.draft == "帮我", ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.input.draft == "帮我打开日历")
        #expect(controller.input.focusToken == focus + 1)
        #expect(sent.isEmpty)
        #expect(feed.messages.isEmpty)
    }
}

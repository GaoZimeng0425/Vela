import Foundation
import Testing
import Transcriber
@testable import Session

/// 对话窗口语音按钮:点一下开录、再点一下停录识别、文字交给输入框;与热键同一套仲裁。
@MainActor
@Suite("ChatVoiceInput")
struct ChatVoiceInputTests {
    typealias FakeMode = SessionCoordinatorTests.FakeMode
    typealias Log = SessionCoordinatorTests.Log

    private struct Harness {
        let voice: ChatVoiceInput
        let coordinator: SessionCoordinator
        let transcriber: ScriptedTranscriber
        let log: Log
        let texts: Box
        let errors: Box
    }

    @MainActor
    final class Box {
        var items: [String] = []
    }

    private func makeHarness(finalText: String = "你好", beginFails: Bool = false) -> Harness {
        let log = Log()
        let coordinator = SessionCoordinator(dictation: FakeMode("dictation", log: log), agent: FakeMode("agent", log: log))
        let transcriber = ScriptedTranscriber()
        transcriber.finalText = finalText
        if beginFails { transcriber.script = .failure(TranscriberError.speechEngineFailed(underlying: "no mic")) }
        let texts = Box()
        let errors = Box()
        let voice = ChatVoiceInput(
            transcriber: transcriber, coordinator: coordinator,
            onText: { texts.items.append($0) }, onError: { errors.items.append($0) })
        return Harness(voice: voice, coordinator: coordinator, transcriber: transcriber, log: log, texts: texts, errors: errors)
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("点一下开录,再点一下识别,文字交给输入框,按钮回到麦克风")
    func recordThenTranscribe() async {
        let h = makeHarness(finalText: " 打开日历 ")
        h.voice.toggle()
        #expect(h.voice.phase == .recording)
        await settle { h.transcriber.beginCalls == 1 }
        #expect(h.transcriber.beginCalls == 1)
        #expect(h.coordinator.isActive)

        h.voice.toggle()
        await settle { h.voice.phase == .idle }
        #expect(h.voice.phase == .idle)
        #expect(h.texts.items == ["打开日历"])
        #expect(h.errors.items.isEmpty)
        #expect(!h.coordinator.isActive)
    }

    @Test("什么都没识别出来:不往输入框塞空文字")
    func emptyResultInsertsNothing() async {
        let h = makeHarness(finalText: "  ")
        h.voice.toggle()
        await settle { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        await settle { h.voice.phase == .idle }
        #expect(h.texts.items.isEmpty)
    }

    @Test("开麦失败:报错并回到麦克风")
    func beginFailureReportsAndResets() async {
        let h = makeHarness(beginFails: true)
        h.voice.toggle()
        await settle { h.voice.phase == .idle }
        #expect(h.voice.phase == .idle)
        #expect(h.errors.items.count == 1)
        #expect(h.texts.items.isEmpty)
    }

    @Test("热键按住抢占:已录到的话照样识别进输入框,热键会话随后开始")
    func hotkeyPreemptsButKeepsText() async {
        let h = makeHarness(finalText: "说到一半")
        h.voice.toggle()
        await settle { h.transcriber.beginCalls == 1 }
        h.coordinator.press(.dictation)
        await settle { h.log.entries.contains("dictation:start") }
        #expect(h.texts.items == ["说到一半"])
        #expect(h.voice.phase == .idle)
        #expect(h.log.entries == ["dictation:start"])
        h.coordinator.release(.dictation)
        await h.coordinator.waitForIdle()
    }

    @Test("听写热键的松开不会结束语音按钮的收音")
    func hotkeyReleaseDoesNotFinishChatVoice() async {
        let h = makeHarness()
        h.voice.toggle()
        await settle { h.transcriber.beginCalls == 1 }
        h.coordinator.release(.dictation)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.voice.phase == .recording)
        #expect(h.texts.items.isEmpty)
        h.voice.toggle()
        await settle { h.voice.phase == .idle }
        #expect(h.texts.items == ["你好"])
    }

    @Test("排队等上一个会话收尾时就点了停:不开收音、不提示没录上、按钮回到麦克风")
    func stopWhileQueued() async {
        let h = makeHarness()
        var missed = 0
        h.coordinator.onMissedUtterance = { missed += 1 }
        h.coordinator.press(.agent)
        await settle { h.log.entries.contains("agent:start") }
        h.voice.toggle()   // 打断 agent,排队
        h.voice.toggle()   // 还没开录就停
        await h.coordinator.waitForIdle()
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.beginCalls == 0)
        #expect(missed == 0)
        #expect(h.texts.items.isEmpty)
    }

    @Test("识别中再点无效")
    func toggleDuringTranscribingIgnored() async {
        let h = makeHarness()
        h.voice.toggle()
        await settle { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        h.voice.toggle()  // 可能已在识别中或已结束:都不应开新一场
        await h.coordinator.waitForIdle()
        #expect(h.transcriber.beginCalls == 1)
        #expect(h.texts.items == ["你好"])
    }
}

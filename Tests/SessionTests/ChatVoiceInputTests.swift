import Foundation
import Testing
import Transcriber
import UsageStats
@testable import Session

/// 对话窗口语音按钮:点一下开录、再点一下停录识别、文字交给输入框;与热键同一套仲裁。
@MainActor
@Suite("ChatVoiceInput", .timeLimit(.minutes(1)))
struct ChatVoiceInputTests {
    typealias FakeMode = SessionCoordinatorTests.FakeMode
    typealias Log = SessionCoordinatorTests.Log

    /// 严格假转写器:会话未结束再 begin 抛错(同真实现);记 end 次数;可让终稿挂住以观察识别中。
    @MainActor
    final class StrictTranscriber: Transcribing, @unchecked Sendable {
        var finalText = ""
        var beginError: (any Error)?
        /// true = endAndFinalize 挂住,直到 `releaseFinal()`
        var holdFinal = false
        /// 开录、收尾、终稿挂住时各发一次
        let changes = ChangeSignal()
        private(set) var beginCalls = 0 { didSet { changes.fire() } }
        private(set) var endCalls = 0 { didSet { changes.fire() } }
        private var inSession = false
        private var continuation: AsyncStream<PartialTranscript>.Continuation?
        private var finalGate: CheckedContinuation<Void, Never>?

        nonisolated func begin() async throws -> AsyncStream<PartialTranscript> {
            try await MainActor.run { try self.beginOnMain() }
        }

        nonisolated func endAndFinalize() async throws -> FinalTranscript {
            let hold = await MainActor.run { self.endOnMain() }
            if hold {
                await withCheckedContinuation { gate in
                    Task { @MainActor in
                        self.finalGate = gate
                        self.changes.fire()
                    }
                }
            }
            return await MainActor.run { FinalTranscript(text: self.finalText, degraded: false) }
        }

        func releaseFinal() {
            finalGate?.resume()
            finalGate = nil
        }

        var isHoldingFinal: Bool { finalGate != nil }

        private func beginOnMain() throws -> AsyncStream<PartialTranscript> {
            beginCalls += 1
            if let beginError { throw beginError }
            guard !inSession else { throw TranscriberError.sessionAlreadyActive }
            inSession = true
            let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
            continuation.yield(PartialTranscript(text: "部分"))
            self.continuation = continuation
            return stream
        }

        private func endOnMain() -> Bool {
            endCalls += 1
            inSession = false
            continuation?.finish()  // 契约:返回前终止部分结果流
            continuation = nil
            return holdFinal
        }
    }

    /// 假记账:只收下记进来的终稿,给断言用
    @MainActor
    final class SpyStats: UsageStatsRecording, @unchecked Sendable {
        var finals: [String] = []
        func record(dictationFinal text: String) async { finals.append(text) }
        func today() async -> DayStats { DayStats() }
        func total() async -> DayStats { DayStats() }
    }

    private struct Harness {
        let voice: ChatVoiceInput
        let coordinator: SessionCoordinator
        let transcriber: StrictTranscriber
        let stats: SpyStats
        let log: Log
        let texts: Box
        let errors: Box
        /// 转写器、按钮状态、模式记录一变就发
        let signal: ChangeSignal
    }

    @MainActor
    final class Box {
        var items: [String] = []
    }

    private func makeHarness(finalText: String = "你好", beginFails: Bool = false) -> Harness {
        let log = Log()
        let coordinator = SessionCoordinator(dictation: FakeMode("dictation", log: log), agent: FakeMode("agent", log: log))
        let transcriber = StrictTranscriber()
        transcriber.finalText = finalText
        if beginFails { transcriber.beginError = TranscriberError.speechEngineFailed(underlying: "no mic") }
        let texts = Box()
        let errors = Box()
        let stats = SpyStats()
        let voice = ChatVoiceInput(
            transcriber: transcriber, coordinator: coordinator,
            onText: { texts.items.append($0) }, onError: { errors.items.append($0) }, stats: stats)
        // 一个信号收三路:转写器自己发,按钮状态与模式记录接进来
        let signal = transcriber.changes
        signal.watch(voice.$phase)
        log.onAdd = { signal.fire() }
        return Harness(voice: voice, coordinator: coordinator, transcriber: transcriber, stats: stats, log: log, texts: texts, errors: errors,
                       signal: signal)
    }

    @Test("点一下开录,再点一下识别,文字交给输入框,按钮回到麦克风")
    func recordThenTranscribe() async {
        let h = makeHarness(finalText: " 打开日历 ")
        h.voice.toggle()
        #expect(h.voice.phase == .recording)
        await h.signal.until { h.transcriber.beginCalls == 1 }
        #expect(h.transcriber.beginCalls == 1)
        #expect(h.coordinator.isActive)

        h.voice.toggle()
        await h.signal.until { h.voice.phase == .idle }
        #expect(h.voice.phase == .idle)
        #expect(h.texts.items == ["打开日历"])
        #expect(h.errors.items.isEmpty)
        #expect(h.transcriber.endCalls == 1)
        #expect(!h.coordinator.isActive)
    }

    @Test("语音听写也记账:识别完记一次,与热键听写同一本账")
    func successfulDictationRecordsUsage() async {
        let h = makeHarness(finalText: " 记一笔 ")
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        await h.signal.until { h.voice.phase == .idle }
        #expect(h.texts.items == ["记一笔"])
        #expect(h.stats.finals == ["记一笔"])
    }

    @Test("什么都没识别出来:不往输入框塞空文字")
    func emptyResultInsertsNothing() async {
        let h = makeHarness(finalText: "  ")
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        await h.signal.until { h.voice.phase == .idle }
        #expect(h.texts.items.isEmpty)
        #expect(h.stats.finals.isEmpty)
    }

    @Test("开麦失败:报错并回到麦克风")
    func beginFailureReportsAndResets() async {
        let h = makeHarness(beginFails: true)
        h.voice.toggle()
        await h.signal.until { h.voice.phase == .idle }
        #expect(h.voice.phase == .idle)
        #expect(h.errors.items.count == 1)
        #expect(h.texts.items.isEmpty)
    }

    @Test("热键按住抢占:已录到的话照样识别进输入框,热键会话随后开始")
    func hotkeyPreemptsButKeepsText() async {
        let h = makeHarness(finalText: "说到一半")
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.coordinator.press(.dictation)
        await h.signal.until { h.log.entries.contains("dictation:start") }
        #expect(h.texts.items == ["说到一半"])
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.endCalls == 1)
        #expect(h.log.entries == ["dictation:start"])
        h.coordinator.release(.dictation)
        await h.coordinator.waitForIdle()
    }

    @Test("听写热键的松开不会结束语音按钮的收音")
    func hotkeyReleaseDoesNotFinishChatVoice() async {
        let h = makeHarness()
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.coordinator.release(.dictation)  // 松键同步路由,当场就定了不转给语音按钮那一场(见 SessionCoordinatorTests)
        #expect(h.voice.phase == .recording)
        #expect(h.texts.items.isEmpty)
        h.voice.toggle()
        await h.signal.until { h.voice.phase == .idle }
        #expect(h.texts.items == ["你好"])
    }

    @Test("排队等上一个会话收尾时就点了停:不开收音、不提示没录上、按钮回到麦克风")
    func stopWhileQueued() async {
        let h = makeHarness()
        var missed = 0
        h.coordinator.onMissedUtterance = { missed += 1 }
        h.coordinator.press(.agent)
        await h.signal.until { h.log.entries.contains("agent:start") }
        h.voice.toggle()   // 打断 agent,排队
        h.voice.toggle()   // 还没开录就停
        await h.coordinator.waitForIdle()
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.beginCalls == 0)
        #expect(missed == 0)
        #expect(h.texts.items.isEmpty)
    }

    @Test("识别中:按钮转圈,再点无效;识别完回到麦克风")
    func toggleDuringTranscribingIgnored() async {
        let h = makeHarness()
        h.transcriber.holdFinal = true
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        await h.signal.until { h.transcriber.isHoldingFinal }
        #expect(h.voice.phase == .transcribing)
        h.voice.toggle()
        h.voice.toggle()
        #expect(h.voice.phase == .transcribing)
        h.transcriber.releaseFinal()
        await h.coordinator.waitForIdle()
        #expect(h.transcriber.beginCalls == 1)
        #expect(h.voice.phase == .idle)
        #expect(h.texts.items == ["你好"])
    }

    @Test("录音中按 Esc(interrupt):关麦,丢弃已录内容")
    func interruptDiscards() async {
        let h = makeHarness()
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.coordinator.interrupt()
        await h.coordinator.waitForIdle()
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.endCalls == 1)
        #expect(h.texts.items.isEmpty)
        #expect(h.errors.items.isEmpty)
        #expect(h.stats.finals.isEmpty)
    }

    @Test("录音中关窗(discard):关麦,丢弃已录内容;之后还能再录")
    func discardThenRecordAgain() async {
        let h = makeHarness()
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.voice.discard()
        await h.coordinator.waitForIdle()
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.endCalls == 1)
        #expect(h.texts.items.isEmpty)

        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 2 }
        h.voice.toggle()
        await h.coordinator.waitForIdle()
        #expect(h.texts.items == ["你好"])
        #expect(h.errors.items.isEmpty)
        #expect(h.stats.finals == ["你好"])  // 作废的那场不记账,重录的这场只记一次
    }

    @Test("排队时就关窗:不开麦,不提示没录上")
    func discardWhileQueued() async {
        let h = makeHarness()
        var missed = 0
        h.coordinator.onMissedUtterance = { missed += 1 }
        h.coordinator.press(.agent)
        await h.signal.until { h.log.entries.contains("agent:start") }
        h.voice.toggle()
        h.voice.discard()
        await h.coordinator.waitForIdle()
        #expect(h.voice.phase == .idle)
        #expect(h.transcriber.beginCalls == 0)
        #expect(missed == 0)
    }

    @Test("录音中免提切换:开免提 Agent 会话抢占,已录内容保留")
    func handsFreeTogglePreemptsKeepingText() async {
        let h = makeHarness(finalText: "留着")
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.coordinator.toggleHandsFree()
        await h.signal.until { h.log.entries.contains("agent:start") }
        #expect(h.texts.items == ["留着"])
        #expect(h.voice.phase == .idle)
        h.coordinator.toggleHandsFree()
        await h.coordinator.waitForIdle()
    }

    @Test("识别中按 Esc(interrupt):已识别的话照常进输入框")
    func interruptWhileTranscribingKeepsText() async {
        let h = makeHarness(finalText: "已经说完")
        h.transcriber.holdFinal = true
        h.voice.toggle()
        await h.signal.until { h.transcriber.beginCalls == 1 }
        h.voice.toggle()
        await h.signal.until { h.transcriber.isHoldingFinal }
        h.coordinator.interrupt()
        h.transcriber.releaseFinal()
        await h.coordinator.waitForIdle()
        #expect(h.texts.items == ["已经说完"])
        #expect(h.voice.phase == .idle)
    }

    @Test("识别结果拼接:英文之间补空格,中文与符号直接相接", arguments: [
        ("", "hello", "hello"),
        ("你好", "世界", "你好世界"),
        ("hello", "world", "hello world"),
        ("Done.", "Next", "Done. Next"),
        ("(", "hello", "(hello"),
        ("https://", "example", "https://example"),
        ("line\n", "next", "line\nnext"),
        ("hello ", "world", "hello world"),
        ("你好", "world", "你好world"),
    ])
    func appending(draft: String, text: String, expected: String) {
        #expect(ChatVoiceInput.appending(text, to: draft) == expected)
    }
}

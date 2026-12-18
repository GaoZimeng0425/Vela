import Foundation
import Testing
import TestWaits
import Transcriber
import ComputerUse
import StatusSurface
import Speaker
@testable import Session

// MARK: - 测试假件
// 注:NSLock 不能出现在 async 函数体内(availability 检查按词法),
// 锁操作一律收进同步辅助方法,async 方法只调辅助。

/// 测试假件;无锁(本测试文件内无并发访问,单 partialTask 顺序消费)
final class ScriptedTranscriber: Transcribing, @unchecked Sendable {
    private var beginCallsStorage = 0
    /// 等 begin 的一方(`waitUntilBegun`);begin 交出流之后放行。begin 与等待方可能在不同任务里,锁保护
    private let beginLock = NSLock()
    private var begun = false
    private var beginWaiters: [CheckedContinuation<Void, Never>] = []

    /// begin() 立刻吐出的部分结果序列;failure 表示 begin 抛错
    var script: Result<[String], Error> = .success([])
    /// endAndFinalize 的返回值
    var finalText = ""
    var beginCalls: Int { beginCallsStorage }

    private var continuation: AsyncStream<PartialTranscript>.Continuation?

    func begin() async throws -> AsyncStream<PartialTranscript> {
        beginCallsStorage += 1
        switch script {
        case .success(let parts):
            let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
            for p in parts { continuation.yield(PartialTranscript(text: p)) }
            self.continuation = continuation
            markBegun().forEach { $0.resume() }
            return stream
        case .failure(let error):
            throw error
        }
    }

    /// 等到 begin 交出部分结果流(会话真正开始录音);已开始则立即返回。带上限:实现退化时当场报红,而不是挂死
    func waitUntilBegun(sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedWaitUntilBegun() }
    }

    private func unboundedWaitUntilBegun() async {
        await withCheckedContinuation { continuation in
            if addBeginWaiter(continuation) { continuation.resume() }
        }
    }

    private func markBegun() -> [CheckedContinuation<Void, Never>] {
        beginLock.lock(); defer { beginLock.unlock() }
        begun = true
        defer { beginWaiters.removeAll() }
        return beginWaiters
    }

    /// 已开始返回 true(调用方自己放行),否则登记等待
    private func addBeginWaiter(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        beginLock.lock(); defer { beginLock.unlock() }
        if begun { return true }
        beginWaiters.append(continuation)
        return false
    }

    /// 遵守 Transcribing 契约:返回前终止部分结果流。
    func endAndFinalize() async throws -> FinalTranscript {
        continuation?.finish()
        continuation = nil
        return FinalTranscript(text: finalText, degraded: false)
    }
}

final class RecordingInjector: TextInjecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _captures = 0
    var injectOutcome: InjectionOutcome = .injectedAX
    var replaceOutcome: InjectionOutcome = .injectedAX
    /// false = 模拟不能 AX 直写的目标(微信/Slack 等),部分结果不上屏
    var liveAccepted = true

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }; return _calls
    }
    var captures: Int {
        lock.lock(); defer { lock.unlock() }; return _captures
    }

    private func record(_ entry: String) {
        lock.lock(); defer { lock.unlock() }; _calls.append(entry)
    }

    func captureTarget() {
        lock.lock(); defer { lock.unlock() }; _captures += 1
    }
    func inject(_ text: String) async -> InjectionOutcome {
        record("inject(\(text))"); return injectOutcome
    }
    func replaceSinceCapture(with text: String) async -> InjectionOutcome {
        record("replace(\(text))"); return replaceOutcome
    }
    func injectLive(_ text: String) async -> Bool {
        record("live(\(text))\(liveAccepted ? "" : "✗")"); return liveAccepted
    }
    func replaceLiveSinceCapture(with text: String) async -> Bool {
        record("liveReplace(\(text))\(liveAccepted ? "" : "✗")"); return liveAccepted
    }
}

/// 实时上屏只成功第一次的注入器(模拟中途 AX 写失败)
final class LiveOnceInjector: TextInjecting, @unchecked Sendable {
    private let inner = RecordingInjector()
    private let lock = NSLock()
    private var liveCount = 0
    var calls: [String] { inner.calls }

    private func nextLiveAccepted() -> Bool {
        lock.lock(); defer { lock.unlock() }
        liveCount += 1
        return liveCount == 1
    }

    func captureTarget() { inner.captureTarget() }
    func inject(_ text: String) async -> InjectionOutcome { await inner.inject(text) }
    func replaceSinceCapture(with text: String) async -> InjectionOutcome {
        await inner.replaceSinceCapture(with: text)
    }
    func injectLive(_ text: String) async -> Bool {
        inner.liveAccepted = nextLiveAccepted()
        return await inner.injectLive(text)
    }
    func replaceLiveSinceCapture(with text: String) async -> Bool {
        inner.liveAccepted = nextLiveAccepted()
        return await inner.replaceLiveSinceCapture(with: text)
    }
}

final class RecordingSound: FeedbackSounding, @unchecked Sendable {
    private let lock = NSLock()
    private var _played: [String] = []
    var played: [String] { lock.lock(); defer { lock.unlock() }; return _played }
    private func record(_ s: String) { lock.lock(); defer { lock.unlock() }; _played.append(s) }
    func playStart() { record("start") }
    func playSuccess() { record("success") }
    func playError() { record("error") }
}

@MainActor
final class RecordingStatus: StatusPresenting {
    var phases: [SessionPhase] = []
    var onGateDecision: (@MainActor (Bool) -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func show(_ phase: SessionPhase) {
        phases.append(phase)
        let ready = waiters
        waiters.removeAll()
        ready.forEach { $0.resume() }
    }

    /// 等到显示过的阶段满足条件:每显示一次重查。带上限:实现退化时当场报红,而不是挂死
    func until(_ condition: @escaping ([SessionPhase]) -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.boundedOnMain(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
    }

    private func unboundedUntil(_ condition: ([SessionPhase]) -> Bool) async {
        while !condition(phases) {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

struct StubError: Error {}

/// 等部分结果消费到指定那条(松手会抢在消费完之前):等状态显示的信号,不按时长
@MainActor
func waitUntilShown(_ partial: String, in status: RecordingStatus, sourceLocation: SourceLocation = #_sourceLocation) async {
    await status.until({ $0.contains(.dictating(partial: partial)) }, sourceLocation: sourceLocation)
}

// MARK: - 用例

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DictationFlowTests {
    @Test func happyPathPartialDeltaAndFinalReplace() async {
        let t = ScriptedTranscriber()
        t.script = .success(["你好", "你好 world", "你好 world 重构"])
        t.finalText = "你好 world 重构一下"
        let inj = RecordingInjector()
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        // 等 partialTask 消费完脚本
        await waitUntilShown("你好 world 重构", in: st)
        await flow.finishDictation()

        #expect(inj.captures == 1)
        // 前缀链:部分结果走 AX 实时上屏,首条注入全文、后续各注入增量;
        // 终稿是第三条 partial 的前缀延伸 → 完整回落链只补增量
        #expect(inj.calls == ["live(你好)", "live( world)", "live( 重构)", "inject(一下)"])
        #expect(!inj.calls.contains { $0.hasPrefix("replace(") })
        #expect(st.phases.first == .dictating(partial: ""))
        #expect(st.phases.contains(.dictating(partial: "你好 world 重构")))
        #expect(st.phases.last == .idle)
    }

    @Test func nonPrefixPartialTriggersReplace() async {
        let t = ScriptedTranscriber()
        t.script = .success(["重构一下", "重构这个视图"])
        t.finalText = "重构这个视图"
        let inj = RecordingInjector()
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        await waitUntilShown("重构这个视图", in: st)
        await flow.finishDictation()

        // 第二条不以第一条为前缀 → 中途就走 AX 整体替换;终稿与屏上一致,不再写
        #expect(inj.calls == ["live(重构一下)", "liveReplace(重构这个视图)"])
    }

    @Test func targetWithoutLiveTyping_holdsPartials_injectsFinalOnce() async {
        // 微信/Slack 式目标:AX 写不进去 → 部分结果只在胶囊里显示,松手一次输入
        let t = ScriptedTranscriber()
        t.script = .success(["把这个", "把这个删掉", "把这个删掉吧"])
        t.finalText = "把这个删掉吧。"
        let inj = RecordingInjector()
        inj.liveAccepted = false
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        await waitUntilShown("把这个删掉吧", in: st)
        await flow.finishDictation()

        // 只试一次实时上屏,失败后不再尝试;终稿整句注入一次
        #expect(inj.calls == ["live(把这个)✗", "inject(把这个删掉吧。)"])
        #expect(st.phases.contains(.dictating(partial: "把这个删掉吧")))
        #expect(st.phases.last == .idle)
    }

    @Test func liveTypingFailsMidway_finalReplacesWhole() async {
        let t = ScriptedTranscriber()
        t.script = .success(["你好", "你好世界"])
        t.finalText = "你好世界!"
        let inj = LiveOnceInjector()
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        await waitUntilShown("你好世界", in: st)
        await flow.finishDictation()

        // 「你好」已上屏;第二条写失败 → 终稿不接续增量,按账本整体替换一次
        #expect(inj.calls == ["live(你好)", "live(世界)✗", "replace(你好世界!)"])
    }

    @Test func liveReplaceFails_prefixFinalStillReplacesWhole() async {
        // 评审 HIGH:实时整体替换半途失败可能把已上屏的字留在选中态,
        // 终稿若接续增量会把它盖掉 → 必须整体替换
        let t = ScriptedTranscriber()
        t.script = .success(["I scream", "Ice cream"])
        t.finalText = "I scream for ice cream"
        let inj = LiveOnceInjector()
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        await waitUntilShown("Ice cream", in: st)
        await flow.finishDictation()

        #expect(inj.calls == ["live(I scream)", "liveReplace(Ice cream)✗", "replace(I scream for ice cream)"])
    }

    @Test func secureFieldFinal_showsNotice_noSuccessSound() async {
        let t = ScriptedTranscriber()
        t.script = .success(["密码"])
        t.finalText = "密码"
        let inj = RecordingInjector()
        inj.liveAccepted = false
        inj.injectOutcome = .skippedSecureField
        let st = RecordingStatus()
        let sound = RecordingSound()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st, sound: sound)

        await flow.startDictation()
        await waitUntilShown("密码", in: st)
        await flow.finishDictation()

        guard case .error = st.phases.last else {
            Issue.record("expected .error, got \(String(describing: st.phases.last))")
            return
        }
        #expect(!sound.played.contains("success"))
    }

    @Test func beginFailureShowsError() async {
        let t = ScriptedTranscriber()
        t.script = .failure(StubError())
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: st)

        await flow.startDictation()
        guard case .error = st.phases.last else {
            Issue.record("expected .error, got \(String(describing: st.phases.last))")
            return
        }
        #expect(st.phases.first == .dictating(partial: ""))
    }

    @Test func injectFailureSurfacesError() async {
        let t = ScriptedTranscriber()
        t.script = .success(["你好"])
        t.finalText = "你好"
        let inj = RecordingInjector()
        inj.liveAccepted = false
        inj.injectOutcome = .failed(reason: "secure field")
        let st = RecordingStatus()
        let sound = RecordingSound()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st, sound: sound)

        await flow.startDictation()
        await waitUntilShown("你好", in: st)
        await flow.finishDictation()
        guard case .error(let msg) = st.phases.last else {
            Issue.record("expected .error")
            return
        }
        #expect(msg.contains("secure field"))
        #expect(sound.played == ["start", "error"]) // 失败不播成功音
    }

    @Test func emptyFinalStillEndsIdle() async {
        let t = ScriptedTranscriber()
        t.script = .success([])
        t.finalText = ""
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: st)

        await flow.startDictation()
        await flow.finishDictation()
        #expect(st.phases.last == .idle)
    }

    // MARK: - SessionMode

    @Test func runUntilReleaseFinalizes() async {
        let t = ScriptedTranscriber()
        t.finalText = "你好世界"
        let injector = RecordingInjector()
        let status = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: injector, status: status)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)
        #expect(injector.calls.last == "inject(你好世界)")
        #expect(status.phases.last == .idle)
    }

    @Test func cancelledSessionClosesMicWithoutFinalInjection() async {
        let t = ScriptedTranscriber()
        t.finalText = "不该出现"
        let injector = RecordingInjector()
        let status = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: injector, status: status)
        let release = ReleaseSignal()
        let task = Task { await flow.run(until: release) }
        await t.waitUntilBegun()
        task.cancel()
        _ = await TestWaits.finished(task)  // 打断后收麦收尾;实现退化时不挂死,到点报红
        #expect(!injector.calls.contains { $0.contains("不该出现") })
        #expect(status.phases.last == .idle)
    }

    // MARK: - 会话记录(ADR-0020)

    private func journalEntries(_ journal: SessionJournal) throws -> [JournalEntry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }
        return try names.sorted().flatMap { try SessionJournal.readLines(journal.directory.appendingPathComponent($0)).map(\.entry) }
    }

    private func tempJournal() -> SessionJournal {
        SessionJournal(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-dict-\(UUID().uuidString)"))
    }

    @Test func journalRecordsDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "你好世界"
        let journal = tempJournal()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), journal: journal)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let all = try journalEntries(journal)
        #expect(all.map(\.type) == ["session-start", "utterance", "injection", "session-end"])
        guard case .sessionStart(let start) = all[0], case .utterance(let said) = all[1],
              case .injection(let injection) = all[2], case .sessionEnd(let end) = all[3] else {
            Issue.record("记录形状不对"); return
        }
        #expect(start.kind == .dictation)
        #expect(said.text == "你好世界" && said.holdMs != nil && said.finalizeMs != nil)
        #expect(injection.ok && injection.live && injection.route == "ax")
        #expect(end.outcome == .done)
    }

    @Test func journalRecordsInterruptedDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "不该出现"
        let journal = tempJournal()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), journal: journal)
        let task = Task { await flow.run(until: ReleaseSignal()) }
        await t.waitUntilBegun()
        task.cancel()
        _ = await TestWaits.finished(task)  // 打断后收麦收尾;实现退化时不挂死,到点报红

        let all = try journalEntries(journal)
        #expect(all.map(\.type) == ["session-start", "utterance", "session-end"])  // 被打断也留下原话,但不输入
        if case .utterance(let said) = all[1] { #expect(said.text == "不该出现") }
        if case .sessionEnd(let end) = all.last { #expect(end.outcome == .interrupted) }
    }

    @Test func journalRecordsEmptyDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = ""
        let journal = tempJournal()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), journal: journal)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)
        let all = try journalEntries(journal)
        #expect(all.map(\.type) == ["session-start", "utterance", "session-end"])
        if case .sessionEnd(let end) = all.last { #expect(end.outcome == .empty) }
    }

    @Test func journalRecordsInjectionFailure() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "写不进去"
        let inj = RecordingInjector()
        inj.injectOutcome = .failed(reason: "目标拒收")
        let journal = tempJournal()
        let flow = DictationFlow(transcriber: t, injector: inj, status: RecordingStatus(), journal: journal)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let all = try journalEntries(journal)
        guard case .injection(let injection) = all.first(where: { $0.type == "injection" }),
              case .sessionEnd(let end) = all.last else {
            Issue.record("缺 injection / session-end"); return
        }
        #expect(!injection.ok && injection.route == "failed")
        #expect(end.outcome == .failed && end.reason == "目标拒收")
    }
}

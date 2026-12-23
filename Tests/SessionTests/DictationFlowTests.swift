import AgentCore
import ComputerUse
import Foundation
import SessionCore
import Speaker
import StatusSurface
import Testing
import TestWaits
import Transcriber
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
    /// 不为 nil 时 endAndFinalize 抛这个错(终稿失败)
    var finalizeError: Error?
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
        if let finalizeError { throw finalizeError }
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
        _ = await TestWaits.finished(task) // 打断后收麦收尾;实现退化时不挂死,到点报红
        #expect(!injector.calls.contains { $0.contains("不该出现") })
        #expect(status.phases.last == .idle)
    }

    // MARK: - 会话记录(ADR-0033 第 11.3 节:一次听写一场会话,开场行没有了——分类在会话头;记录是事件流里的

    // vela/utterance、vela/injection 与收尾的 vela/dictation-end(第 9 节第 5 条,2026-12-19 用户定加回来),
    // 前两种的载荷形状仍是 JournalEntry 那两份)

    /// 听写的那场会话:盘上按种类只有这一场;交回分类与事件里的自有记录(按先后)
    private func dictationRecords(_ sessions: AgentSessions) async throws
        -> (kind: String?, records: [(type: String, data: SessionCore.JSONValue)]) {
        let stored = await sessions.stored(kind: AgentSessions.dictationKind)
        let snapshot = try #require(stored.first)
        let events = try await sessions.events(of: snapshot.header.id)
        let records = events.compactMap { event -> (type: String, data: SessionCore.JSONValue)? in
            guard case .plugin(let record) = event.data else { return nil }
            return (record.type, record.data)
        }
        return (snapshot.header.vela?.kind, records)
    }

    private func decoded<T: Decodable>(_ value: SessionCore.JSONValue, as type: T.Type = T.self) -> T? {
        try? JSONDecoder().decode(T.self, from: Data(value.encoded().utf8))
    }

    @Test func journalRecordsDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "你好世界"
        let (sessions, root) = try tempSessions("dict")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let (kind, records) = try await dictationRecords(sessions)
        // 开场行换成了会话头的分类;收尾是最后一条 vela/dictation-end
        #expect(kind == AgentSessions.dictationKind)
        #expect(records.map(\.type) == [VelaRecordType.utterance.rawValue, VelaRecordType.injection.rawValue,
                                        VelaRecordType.dictationEnd.rawValue])
        let ended = try #require(decoded(records[2].data, as: DictationEnd.self))
        #expect(ended.outcome == .done && ended.reason == nil && ended.totalMs >= 0)
        let said = try #require(decoded(records[0].data, as: JournalEntry.Utterance.self))
        #expect(said.text == "你好世界" && said.holdMs != nil && said.finalizeMs != nil)
        let injection = try #require(decoded(records[1].data, as: JournalEntry.Injection.self))
        #expect(injection.ok && injection.live && injection.route == "ax")
    }

    @Test func journalRecordsInterruptedDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "不该出现"
        let (sessions, root) = try tempSessions("dict-interrupted")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), sessions: sessions)
        let task = Task { await flow.run(until: ReleaseSignal()) }
        await t.waitUntilBegun()
        task.cancel()
        _ = await TestWaits.finished(task) // 打断后收麦收尾;实现退化时不挂死,到点报红

        let (_, records) = try await dictationRecords(sessions)
        // 被打断也留下原话,但不输入;收尾记 interrupted
        #expect(records.map(\.type) == [VelaRecordType.utterance.rawValue, VelaRecordType.dictationEnd.rawValue])
        let ended = try #require(decoded(records[1].data, as: DictationEnd.self))
        #expect(ended.outcome == .interrupted && ended.reason == nil)
        let said = try #require(decoded(records[0].data, as: JournalEntry.Utterance.self))
        #expect(said.text == "不该出现")
    }

    @Test func journalRecordsEmptyDictation() async throws {
        let t = ScriptedTranscriber()
        t.finalText = ""
        let (sessions, root) = try tempSessions("dict-empty")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)
        let (_, records) = try await dictationRecords(sessions)
        // 没听到内容:留下原话(空),没有注入记录;收尾记 empty
        #expect(records.map(\.type) == [VelaRecordType.utterance.rawValue, VelaRecordType.dictationEnd.rawValue])
        let ended = try #require(decoded(records[1].data, as: DictationEnd.self))
        #expect(ended.outcome == .empty && ended.reason == nil)
        let said = try #require(decoded(records[0].data, as: JournalEntry.Utterance.self))
        #expect(said.text == "")
    }

    @Test func journalRecordsInjectionFailure() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "写不进去"
        let inj = RecordingInjector()
        inj.injectOutcome = .failed(reason: "目标拒收")
        let (sessions, root) = try tempSessions("dict-failed")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: inj, status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let (_, records) = try await dictationRecords(sessions)
        let record = try #require(records.first { $0.type == VelaRecordType.injection.rawValue })
        let injection = try #require(decoded(record.data, as: JournalEntry.Injection.self))
        #expect(!injection.ok && injection.route == "failed") // 失败的原因进浮窗
        let ended = try endRecord(records)
        #expect(ended.outcome == .failed && ended.reason == "目标拒收") // 也进收尾记录
    }

    // MARK: 收尾记录(vela/dictation-end):切换前旧格式收尾行的规矩照搬——默认做完,第一次出错留底

    private func endRecord(_ records: [(type: String, data: SessionCore.JSONValue)]) throws -> DictationEnd {
        let record = try #require(records.first { $0.type == VelaRecordType.dictationEnd.rawValue })
        return try #require(decoded(record.data, as: DictationEnd.self))
    }

    @Test func journalRecordsSecureFieldAsFailed() async throws {
        let t = ScriptedTranscriber()
        t.finalText = "密码"
        let inj = RecordingInjector()
        inj.liveAccepted = false
        inj.injectOutcome = .skippedSecureField
        let (sessions, root) = try tempSessions("dict-secure")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: inj, status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let (_, records) = try await dictationRecords(sessions)
        // 没输进去也留一条注入记录(ok 为假、route 是 secure),收尾记失败与原因
        #expect(records.map(\.type) == [VelaRecordType.utterance.rawValue, VelaRecordType.injection.rawValue,
                                        VelaRecordType.dictationEnd.rawValue])
        let injection = try #require(decoded(records[1].data, as: JournalEntry.Injection.self))
        #expect(!injection.ok && injection.route == "secure")
        let ended = try endRecord(records)
        #expect(ended.outcome == .failed && ended.reason == "密码输入框")
    }

    @Test func journalRecordsBeginFailure_firstFailureWinsOverEmpty() async throws {
        let t = ScriptedTranscriber()
        t.script = .failure(StubError())
        let (sessions, root) = try tempSessions("dict-begin-failed")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let (_, records) = try await dictationRecords(sessions)
        // 启动失败在先、没听到内容在后:留先到的那条
        let ended = try endRecord(records)
        #expect(ended.outcome == .failed)
        #expect(ended.reason?.hasPrefix("启动失败:") == true)
    }

    @Test func journalRecordsFinalizeFailureAsFailed() async throws {
        let t = ScriptedTranscriber()
        t.finalizeError = StubError()
        let (sessions, root) = try tempSessions("dict-finalize-failed")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: RecordingStatus(), sessions: sessions)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)

        let (_, records) = try await dictationRecords(sessions)
        let ended = try endRecord(records)
        #expect(ended.outcome == .failed)
        #expect(ended.reason?.hasPrefix("终稿失败:") == true)
    }
}

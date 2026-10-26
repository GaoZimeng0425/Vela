import Foundation
import Testing
import Transcriber
import TextInjector
import StatusSurface
@testable import Session

// MARK: - 测试假件
// 注:NSLock 不能出现在 async 函数体内(availability 检查按词法),
// 锁操作一律收进同步辅助方法,async 方法只调辅助。

/// 测试假件;无锁(本测试文件内无并发访问,单 partialTask 顺序消费)
final class ScriptedTranscriber: Transcribing, @unchecked Sendable {
    private var beginCallsStorage = 0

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
            return stream
        case .failure(let error):
            throw error
        }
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
}

@MainActor
final class RecordingStatus: StatusPresenting {
    var phases: [SessionPhase] = []
    var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) { phases.append(phase) }
}

struct StubError: Error {}

// MARK: - 用例

@MainActor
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
        try? await Task.sleep(for: .milliseconds(50))
        await flow.finishDictation()

        #expect(inj.captures == 1)
        // 前缀链:首条(旧文本为空)注入全文,后续各注入增量;
        // 终稿是第三条 partial 的前缀延伸 → 仍走增量(屏上文字等价,少一次替换)
        #expect(inj.calls.contains("inject(你好)"))
        #expect(inj.calls.contains("inject( world)"))
        #expect(inj.calls.contains("inject( 重构)"))
        #expect(inj.calls.last == "inject(一下)")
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
        let flow = DictationFlow(transcriber: t, injector: inj, status: RecordingStatus())

        await flow.startDictation()
        try? await Task.sleep(for: .milliseconds(50))
        await flow.finishDictation()

        // 第二条不以第一条为前缀 → 中途就走整体替换
        #expect(inj.calls.contains("inject(重构一下)"))
        #expect(inj.calls.contains("replace(重构这个视图)"))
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
        inj.injectOutcome = .failed(reason: "secure field")
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: inj, status: st)

        await flow.startDictation()
        try? await Task.sleep(for: .milliseconds(50))
        guard case .error(let msg) = st.phases.last else {
            Issue.record("expected .error")
            return
        }
        #expect(msg.contains("secure field"))
    }

    @Test func emptyFinalStillEndsIdle() async {
        let t = ScriptedTranscriber()
        t.script = .success([])
        t.finalText = ""
        let st = RecordingStatus()
        let flow = DictationFlow(transcriber: t, injector: RecordingInjector(), status: st)

        await flow.startDictation()
        try? await Task.sleep(for: .milliseconds(30))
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
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await task.value
        #expect(!injector.calls.contains { $0.contains("不该出现") })
        #expect(status.phases.last == .idle)
    }
}

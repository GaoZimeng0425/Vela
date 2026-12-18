import AudioIn
import Foundation
import Testing
import TestWaits
@testable import Transcriber

// MARK: - 测试替身

/// 假实时段:begin 后按脚本异步吐部分结果,end 时终结流并返回预设末值/PCM。
actor FakeRealtimeEngine: RealtimeTranscribingEngine {
    private(set) var prewarmCount = 0
    let script: [String]
    let tail: String
    let samples: [Float]
    let finalization: SystemFinalization
    let segments: [TranscriptSegment]
    private(set) var beginCount = 0
    private(set) var endCount = 0
    private var continuation: AsyncStream<PartialTranscript>.Continuation?

    init(script: [String], tail: String? = nil, samples: [Float]? = nil,
         finalization: SystemFinalization = .finalized, segments: [TranscriptSegment] = []) {
        self.segments = segments
        self.script = script
        self.tail = tail ?? script.last ?? ""
        self.samples = samples ?? (script.isEmpty ? [] : [Float](repeating: 0.01, count: 1_600))
        self.finalization = finalization
    }

    func prewarm() async {
        guard prewarmCount == 0 else { return }  // 幂等:与真引擎的 prewarmTask 守卫同语义
        prewarmCount += 1
    }

    func beginSession() async throws -> AsyncStream<PartialTranscript> {
        beginCount += 1
        let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
        self.continuation = continuation
        // 脚本一次吐完(按序进缓冲);不 finish:真引擎语义 = 由 endSession 终结流
        for text in script { continuation.yield(PartialTranscript(text: text)) }
        return stream
    }

    func endSession() async -> RealtimeSessionResult {
        endCount += 1
        continuation?.finish() // 契约:endSession 保证 begin 流终止(缓冲值先排空再终止)
        continuation = nil
        return RealtimeSessionResult(tail: tail, segments: segments, samples: samples, finalization: finalization)
    }
}

/// 收集器:并发安全地收集部分结果;`waitForCount` 等收到第几条,每收一条放行一次。
actor PartialCollector {
    private(set) var items: [PartialTranscript] = []
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func add(_ item: PartialTranscript) {
        items.append(item)
        let ready = waiters.filter { $0.count <= items.count }
        waiters.removeAll { $0.count <= items.count }
        ready.forEach { $0.continuation.resume() }
    }

    var texts: [String] { items.map(\.text) }

    /// 等到收满 `count` 条(已满则立即返回);实现退化、一直收不满时到点记一条失败(记在调用处),不再挂住。
    /// 标 nonisolated:等待包进 TestWaits 的子任务里跑,不必先进 actor 再把闭包送出隔离域
    nonisolated func waitForCount(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedWaitForCount(count) }
    }

    private func unboundedWaitForCount(_ count: Int) async {
        guard items.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

// MARK: - SystemFinalDraft 直通终稿(工单 03:终稿=系统定稿)

struct SystemFinalDraftTests {
    @Test("引擎定稿成功:终稿=实时末值,不降级")
    func finalized() async throws {
        let outcome = try await SystemFinalDraft().finalize(
            recording: RecordingSession(samples: [0.01], sampleRate: 16_000),
            realtimeTail: "打开备忘录", realtimeSegments: [], systemFinalization: .finalized)
        #expect(outcome == FinalTranscript(text: "打开备忘录", degraded: false, segments: []))
    }

    @Test("引擎定稿失败:终稿回落未定稿文本,如实标降级")
    func engineDegraded() async throws {
        let outcome = try await SystemFinalDraft().finalize(
            recording: RecordingSession(samples: [0.01], sampleRate: 16_000),
            realtimeTail: "打开备未", realtimeSegments: [], systemFinalization: .degraded)
        #expect(outcome == FinalTranscript(text: "打开备未", degraded: true, segments: []))
    }

    @Test("片段时间原样带进终稿(ADR-0019 第 6 条)")
    func segmentsPassThrough() async throws {
        let segments = [
            TranscriptSegment(text: "把这个", start: 0.2, end: 0.9),
            TranscriptSegment(text: "删掉", start: 1.4, end: 1.8),
        ]
        let outcome = try await SystemFinalDraft().finalize(
            recording: RecordingSession(samples: [0.01], sampleRate: 16_000),
            realtimeTail: "把这个删掉", realtimeSegments: segments, systemFinalization: .finalized)
        #expect(outcome.segments == segments)
    }
}

// MARK: - 预热(工单 19)

@Suite(.timeLimit(.minutes(1)))
struct PrewarmTests {
    @Test("prewarm 经 HybridTranscriber 透传到引擎,且幂等(重复调只预热一次)")
    func prewarmDelegatesAndIsIdempotent() async throws {
        let engine = FakeRealtimeEngine(script: ["a"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        await t.prewarm()
        await t.prewarm()
        #expect(await engine.prewarmCount == 1)
    }

    @Test("预热后正常开会话,语义不变")
    func sessionAfterPrewarm() async throws {
        let engine = FakeRealtimeEngine(script: ["打开", "打开备忘录"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        await t.prewarm()
        let stream = try await t.begin()
        let collector = PartialCollector()
        let consumer = Task { for await p in stream { await collector.add(p) } }
        await collector.waitForCount(2)
        let final = try await t.endAndFinalize().text
        _ = await TestWaits.finished(consumer)
        #expect(final == "打开备忘录")
    }
}

// MARK: - HybridTranscriber 编排语义

@Suite(.timeLimit(.minutes(1)))
struct HybridTranscriberTests {
    // 替换语义:终稿 = finalizer 输出,整体替换全部部分结果(不是拼接/追加)
    @Test func endAndFinalizeReplacesPartials() async throws {
        let finalizerCalls = Calls()
        let engine = FakeRealtimeEngine(script: ["打开", "打开备忘", "打开备忘录"])
        let t = HybridTranscriber(engine: engine, finalizer: ClosureFinalDraft { _, _, tail, _ in
            await finalizerCalls.record(tail: tail)
            return FinalTranscript(text: "打开备忘录。", degraded: false)
        })

        let collector = PartialCollector()
        let stream = try await t.begin()
        let consumer = Task { for await p in stream { await collector.add(p) } }

        await collector.waitForCount(3)
        let final = try await t.endAndFinalize().text
        _ = await TestWaits.finished(consumer)

        #expect(final == "打开备忘录。")
        #expect(await collector.texts == ["打开", "打开备忘", "打开备忘录"])
        #expect(await finalizerCalls.tails == ["打开备忘录"]) // finalizer 收到实时末值
        #expect(await t.lastFinal == FinalTranscript(text: "打开备忘录。", degraded: false))
    }

    // 终稿附上整段录音(会话记录存档用,ADR-0020);录音不参与终稿相等比较
    @Test func endAndFinalizeAttachesRecording() async throws {
        let engine = FakeRealtimeEngine(script: ["好"], samples: [0.01, -0.02])
        let t = HybridTranscriber(engine: engine, finalizer: ClosureFinalDraft { _, _, tail, _ in
            FinalTranscript(text: tail, degraded: false)
        })
        let stream = try await t.begin()
        let consumer = Task { for await _ in stream {} }
        let final = try await t.endAndFinalize()
        _ = await TestWaits.finished(consumer)
        #expect(final.audio?.samples == [0.01, -0.02])
        #expect(final.audio?.sampleRate == 16_000)
        #expect(final == FinalTranscript(text: final.text, degraded: false))
    }

    // endAndFinalize 返回后,begin 流必已终止
    @Test func beginStreamTerminatesAfterFinalize() async throws {
        let engine = FakeRealtimeEngine(script: ["你好"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        let stream = try await t.begin()
        _ = try await t.endAndFinalize()

        // 排空(可能还有缓冲值);断言循环必须退出:实现退化(流不终结)时到点记一条失败,不再挂住
        let drained = await TestWaits.bounded { for await _ in stream {} }
        #expect(drained != nil)
    }

    // 消费者提前取消 begin 流,endAndFinalize 仍正常出终稿且不挂死
    @Test func consumerCancellationDoesNotBreakFinalize() async throws {
        let engine = FakeRealtimeEngine(script: ["第一句", "第二句", "第三句"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        let stream = try await t.begin()

        let collector = PartialCollector()
        let consumer = Task {
            for await p in stream {
                await collector.add(p)
                break // 拿到第一个就离场 → 流取消
            }
        }
        await collector.waitForCount(1)
        consumer.cancel()
        _ = await TestWaits.finished(consumer)

        let final = try await t.endAndFinalize().text
        #expect(final == "第三句") // 直通终稿 = 实时末值(引擎定稿成功,不降级)
        #expect(await t.lastFinal?.degraded == false)
    }

    // 空音频:endAndFinalize 返回 "" 不抛错,且不调用 finalizer
    @Test func emptyAudioReturnsEmptyWithoutFinalizer() async throws {
        let finalizerCalls = Calls()
        let engine = FakeRealtimeEngine(script: [], tail: "", samples: [])
        let t = HybridTranscriber(engine: engine, finalizer: ClosureFinalDraft { _, _, _, _ in
            await finalizerCalls.record(tail: "should-not-be-called")
            return FinalTranscript(text: "不应出现", degraded: false)
        })
        let stream = try await t.begin()

        let final = try await t.endAndFinalize().text
        #expect(final == "")
        #expect(await finalizerCalls.count == 0)
        #expect(await t.lastFinal == FinalTranscript(text: "", degraded: false, segments: []))

        // 排空收尾:实现退化(流不终结)时到点记一条失败,不再挂住
        _ = await TestWaits.bounded { for await _ in stream {} }
    }

    // 片段时间(ADR-0019 第 6 条):引擎片段经直通终稿到达 endAndFinalize 返回值
    @Test func segmentsFlowFromEngineToFinal() async throws {
        let segments = [
            TranscriptSegment(text: "把这个", start: 0.2, end: 0.9),
            TranscriptSegment(text: "删掉", start: 1.4, end: 1.8),
        ]
        let engine = FakeRealtimeEngine(script: ["把这个"], tail: "把这个删掉", segments: segments)
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        let stream = try await t.begin()

        let final = try await t.endAndFinalize()
        #expect(final == FinalTranscript(text: "把这个删掉", degraded: false, segments: segments))
        #expect(await t.lastFinal == final)

        // 排空收尾:实现退化(流不终结)时到点记一条失败,不再挂住
        _ = await TestWaits.bounded { for await _ in stream {} }
    }

    // 未 begin 就 end:空终稿,片段为空(不是 nil——空会话的时间信息是「无片段」而非「不提供」)
    @Test func endWithoutBeginGivesEmptySegments() async throws {
        let t = HybridTranscriber(engine: FakeRealtimeEngine(script: []), finalizer: SystemFinalDraft())
        #expect(try await t.endAndFinalize() == .empty)
        #expect(FinalTranscript.empty.segments == [])
    }

    // 降级标记:引擎定稿失败 → 直通终稿如实标降级(工单 03:回落未定稿文本)
    @Test func degradedFlagFlowsToLastFinal() async throws {
        let engine = FakeRealtimeEngine(script: ["重构一下"], tail: "重构一下 SwiftUI 视图",
                                        finalization: .degraded)
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        _ = try await t.begin()
        let final = try await t.endAndFinalize().text
        #expect(final == "重构一下 SwiftUI 视图")
        let last = await t.lastFinal
        #expect(last?.text == "重构一下 SwiftUI 视图")
        #expect(last?.degraded == true)
    }

    // finalizer 收到整段 PCM(采样数与采样率透传)
    @Test func finalizerReceivesRecordingPCM() async throws {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: (count: Int, rate: Double)?
            var value: (count: Int, rate: Double)? {
                get { lock.lock(); defer { lock.unlock() }; return stored }
                set { lock.lock(); defer { lock.unlock() }; stored = newValue }
            }
        }
        let engine = FakeRealtimeEngine(script: ["x"], tail: "t", samples: [0, 1, 2, 3, 4])
        let received = Box()
        let t = HybridTranscriber(engine: engine, finalizer: ClosureFinalDraft { samples, rate, _, _ in
            received.value = (samples.count, rate)
            return FinalTranscript(text: "f", degraded: false)
        })
        _ = try await t.begin()
        _ = try await t.endAndFinalize()
        #expect(received.value?.count == 5)
        #expect(received.value?.rate == 16_000)
    }

    // 会话内重复 begin 抛错
    @Test func doubleBeginThrows() async throws {
        let engine = FakeRealtimeEngine(script: ["a"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        _ = try await t.begin()
        do {
            _ = try await t.begin()
            Issue.record("expected sessionAlreadyActive")
        } catch let error as TranscriberError {
            guard case .sessionAlreadyActive = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
        _ = try await t.endAndFinalize()
    }

    // 未 begin 直接 end:按空会话处理,不抛错
    @Test func endWithoutBeginReturnsEmpty() async throws {
        let t = HybridTranscriber(engine: FakeRealtimeEngine(script: []), finalizer: SystemFinalDraft())
        let final = try await t.endAndFinalize().text
        #expect(final == "")
    }

    // 终稿后可重入:begin/end 两次会话各自独立
    @Test func newSessionAfterFinalize() async throws {
        let engine = FakeRealtimeEngine(script: ["一"])
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())

        _ = try await t.begin()
        let first = try await t.endAndFinalize().text
        #expect(first == "一")

        _ = try await t.begin() // 不抛 sessionAlreadyActive
        let second = try await t.endAndFinalize().text
        #expect(second == "一")
        #expect(await engine.beginCount == 2)
        #expect(await engine.endCount == 2)
    }

    // 部分结果按序转发
    @Test func partialsRelayInOrder() async throws {
        let script = (0..<10).map { "部分\($0)" }
        let engine = FakeRealtimeEngine(script: script)
        let t = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())
        let collector = PartialCollector()
        let stream = try await t.begin()
        let consumer = Task { for await p in stream { await collector.add(p) } }
        await collector.waitForCount(10)
        _ = try await t.endAndFinalize()
        _ = await TestWaits.finished(consumer)
        #expect(await collector.texts == script)
    }
}

// MARK: - finalizer 调用记录

actor Calls {
    private(set) var tails: [String] = []
    func record(tail: String) { tails.append(tail) }
    var count: Int { tails.count }
}

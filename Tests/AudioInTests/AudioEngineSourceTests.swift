import AVFoundation
import Foundation
import Testing
@testable import AudioIn

/// I3 验收:拼接完整性、重入 100 次、空按不抛错、幂等 start、
/// 权限结构化错误、中断通知转发。真引擎层(SystemAudioEngine)为薄层不单测。
@Suite struct AudioEngineSourceTests {

    // MARK: - 拼接纯逻辑(注入假 PCM 块)

    @Test func assemblerConcatenatesBlocksInOrder() {
        var assembler = PCMAssembler()
        assembler.append([0, 1, 2])
        assembler.append([3])
        assembler.append([4, 5, 6, 7])
        #expect(assembler.samples == [0, 1, 2, 3, 4, 5, 6, 7])
        #expect(assembler.appendedBlocks == 3)
    }

    @Test func assemblerTakeAllResetsForNextSession() {
        var assembler = PCMAssembler()
        assembler.append([9, 9, 9])
        #expect(assembler.takeAll() == [9, 9, 9])
        #expect(assembler.samples.isEmpty)
        #expect(assembler.appendedBlocks == 0)
        assembler.append([1])
        #expect(assembler.samples == [1])
    }

    // MARK: - 格式换算

    @Test func converterPassthroughKeepsSamplesExact() throws {
        let converter = try #require(FormatConverter(inputFormat: TestFormats.mono16k))
        let buffer = makeRampBuffer(format: TestFormats.mono16k, frames: 512, base: 0.25)
        #expect(converter.convert(buffer) == samples(of: buffer))
    }

    @Test func converterDownmixesAndResamples48kStereoConstantTo16kMono() throws {
        let converter = try #require(FormatConverter(inputFormat: TestFormats.stereo48k))
        // 0.1 秒 48k 立体声恒值 → 约 1600 帧 16k 单声道。
        // 实测:重采样器首块有 ~240 帧启动延迟(帧数偏少)且开头有滤波瞬态,
        // 尾部进入稳态后幅值精确保持 → 帧数按区间断言,幅值只验稳态尾段。
        let input = makeConstantBuffer(format: TestFormats.stereo48k, frames: 4_800, amplitude: 0.5)
        let output = converter.convert(input)

        // 工单 21:按请求帧数切片后,4800 帧(>4096 且非 4096 倍数)单块应约 1600 帧
        // (旧「一次塞整块」写法只出 1365——超出的 704 帧被截掉,约丢 15%)
        #expect((1_560...1_640).contains(output.count))
        let steadyTail = output.suffix(200)
        #expect(!steadyTail.isEmpty)
        if !steadyTail.isEmpty {
            let maxDeviation = steadyTail.map { abs($0 - 0.5) }.max() ?? 1
            #expect(maxDeviation < 0.01) // 稳态段:降采样/降混后幅值保持
        }
    }

    @Test func converterSlicesByRequestedFramesAcrossBlocks() throws {
        // 工单 21:连续多块累计约等于块数 × 名义输出;块大小 >4096 且非 4096 整数倍
        let converter = try #require(FormatConverter(inputFormat: TestFormats.stereo48k))
        let blocks = 5
        var total = 0
        for _ in 0..<blocks {
            let input = makeConstantBuffer(format: TestFormats.stereo48k, frames: 4_800, amplitude: 0.5)
            total += converter.convert(input).count
        }
        // 名义 5 × 1600 = 8000;稳态后无截断,容差收 ±2%
        #expect((7_840...8_160).contains(total))
    }

    @Test func converterRejectsDegenerateInputFormat() {
        // 0 采样率/0 声道 → 无输入设备(拔麦后 inputFormat 的典型形态)
        #expect(FormatConverter(inputFormat: TestFormats.degenerate) == nil)
    }

    @Test func converterEmptyBufferYieldsNoSamples() throws {
        let converter = try #require(FormatConverter(inputFormat: TestFormats.mono16k))
        let empty = AVAudioPCMBuffer(pcmFormat: TestFormats.mono16k, frameCapacity: 64)!
        empty.frameLength = 0
        #expect(converter.convert(empty).isEmpty)
    }

    // MARK: - start → 数据 → stop 整段拼接

    @Test func stopReturnsConcatenatedSessionFromTapBlocks() async throws {
        let (source, engine) = makeSource(format: TestFormats.mono16k)
        try await source.start()

        let block1 = makeRampBuffer(format: TestFormats.mono16k, frames: 100, base: 0)
        let block2 = makeRampBuffer(format: TestFormats.mono16k, frames: 200, base: 0.1)
        let block3 = makeRampBuffer(format: TestFormats.mono16k, frames: 300, base: 0.3)
        engine.deliver(block1)
        engine.deliver(block2)
        engine.deliver(block3)

        let session = await source.stop()
        #expect(session.samples == samples(of: block1) + samples(of: block2) + samples(of: block3)) // 逐样本拼接完整性
        #expect(session.sampleRate == 16_000)
        #expect(abs(session.duration - 600.0 / 16_000.0) < 1e-9)
        #expect(!engine.isRunning)
        #expect(engine.installCount == 1)
        #expect(engine.removeCount == 1)
    }

    @Test func pipelineResamplesHardwareFormatTo16kMono() async throws {
        let (source, engine) = makeSource(format: TestFormats.stereo48k)
        try await source.start()

        // 三个 48k 立体声块 ≈ 0.3 秒 → 名义 4800 帧 16k 单声道。
        // 实测:首块启动延迟 ~240 帧 + stop 时重采样器内滞留 ~百帧尾部,
        // 跨块数据不丢但总数略少于名义值 → 区间断言 + 稳态尾段验幅值。
        for _ in 0..<3 {
            engine.deliver(makeConstantBuffer(format: TestFormats.stereo48k, frames: 4_800, amplitude: 0.25))
        }

        let session = await source.stop()
        #expect(session.sampleRate == 16_000)
        #expect((4_400...4_850).contains(session.samples.count))
        let steadyTail = session.samples.suffix(200)
        #expect(!steadyTail.isEmpty)
        if !steadyTail.isEmpty {
            let maxDeviation = steadyTail.map { abs($0 - 0.25) }.max() ?? 1
            #expect(maxDeviation < 0.01)
        }
    }

    // MARK: - 空按(立即松开)

    @Test func emptyTapReturnsEmptySessionWithoutThrowing() async throws {
        let (source, engine) = makeSource(format: TestFormats.mono16k)
        try await source.start()
        let session = await source.stop() // 不 deliver 任何块
        #expect(session.samples.isEmpty)
        #expect(session.duration == 0)
        #expect(!engine.isRunning)
    }

    @Test func stopWithoutStartReturnsEmptySessionWithoutThrowing() async {
        let (source, _) = makeSource(format: TestFormats.mono16k)
        let session = await source.stop()
        #expect(session.samples.isEmpty)
    }

    // MARK: - start 幂等

    @Test func startIsIdempotent() async throws {
        let (source, engine) = makeSource(format: TestFormats.mono16k)
        try await source.start()
        try await source.start() // 重复 start:不炸、不重置、不重复安装

        engine.deliver(makeRampBuffer(format: TestFormats.mono16k, frames: 128, base: 0.5))

        let session = await source.stop()
        #expect(session.samples.count == 128) // 数据只计一次
        #expect(engine.installCount == 1)     // tap 只装一次
        #expect(engine.startCount == 1)       // 引擎只启一次
    }

    // MARK: - 重入 100 次(I3 验收:≥ 数百次可重入,单测跑 100)

    @Test func reentryHundredCyclesKeepsSegmentsComplete() async throws {
        let (source, engine) = makeSource(format: TestFormats.mono16k)
        let expected = samples(of: makeRampBuffer(format: TestFormats.mono16k, frames: 160, base: 0))
            + samples(of: makeRampBuffer(format: TestFormats.mono16k, frames: 240, base: 0.2))
        let blockA = makeRampBuffer(format: TestFormats.mono16k, frames: 160, base: 0)
        let blockB = makeRampBuffer(format: TestFormats.mono16k, frames: 240, base: 0.2)

        for cycle in 0..<100 {
            try await source.start()
            engine.deliver(blockA)
            engine.deliver(blockB)
            let session = await source.stop()
            #expect(session.samples == expected, "cycle \(cycle): 段被污染或丢失")
            #expect(!engine.isRunning, "cycle \(cycle): 引擎未停")
        }
        #expect(engine.installCount == 100)
        #expect(engine.removeCount == 100)
    }

    // MARK: - 权限

    @Test func startThrowsStructuredErrorWhenPermissionDenied() async {
        let (source, _) = makeSource(format: TestFormats.mono16k, authorizationStatus: { .denied })
        await #expect(throws: AudioSourceError.microphonePermissionDenied) {
            try await source.start()
        }
    }

    @Test func startThrowsStructuredErrorWhenPermissionNotDetermined() async {
        let (source, _) = makeSource(format: TestFormats.mono16k, authorizationStatus: { .notDetermined })
        await #expect(throws: AudioSourceError.microphonePermissionDenied) {
            try await source.start()
        }
    }

    @Test func permissionErrorCarriesUserGuidance() async {
        let (source, engine) = makeSource(format: TestFormats.mono16k, authorizationStatus: { .denied })
        do {
            try await source.start()
            Issue.record("未授权 start 必须抛错")
        } catch let error as AudioSourceError {
            let text = String(describing: error)
            #expect(text.contains("系统设置"))
            #expect(text.contains("麦克风"))
            #expect(error == .microphonePermissionDenied)
        } catch {
            Issue.record("应为 AudioSourceError,实际 \(error)")
        }
        #expect(engine.installCount == 0) // 未授权时不得碰引擎
        let session = await source.stop() // 失败后 stop 仍安全
        #expect(session.samples.isEmpty)
    }

    // MARK: - 无输入设备

    @Test func startThrowsWhenInputFormatIsDegenerate() async {
        let (source, engine) = makeSource(format: TestFormats.degenerate)
        await #expect(throws: AudioSourceError.noInputDevice) {
            try await source.start()
        }
        #expect(engine.installCount == 0)
    }

    // MARK: - 中断通知转发(macOS 无 AVAudioSession → AVAudioEngineConfigurationChange)
    // 用私有通知中心隔离:并行测试共享 .default 会互相串事件

    @Test func interruptionNotificationForwardsToStream() async throws {
        let center = NotificationCenter()
        let (source, _) = makeSource(format: TestFormats.mono16k, notificationCenter: center)
        var iterator = source.interruptions.makeAsyncIterator()

        // queue: nil → 观察者块在发帖线程同步 yield,AsyncStream 缓冲后再消费也拿得到
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)

        let event = await iterator.next()
        #expect(event != nil)
    }

    @Test func interruptionStreamDeliversMultipleEvents() async throws {
        let center = NotificationCenter()
        let (source, _) = makeSource(format: TestFormats.mono16k, notificationCenter: center)
        var iterator = source.interruptions.makeAsyncIterator()

        center.post(name: .AVAudioEngineConfigurationChange, object: nil)
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)

        #expect(await iterator.next() != nil)
        #expect(await iterator.next() != nil)
    }

    @Test func unrelatedNotificationsDoNotEmitInterruption() async throws {
        let center = NotificationCenter()
        let (source, _) = makeSource(format: TestFormats.mono16k, notificationCenter: center)
        let iterator = IteratorBox(source.interruptions.makeAsyncIterator())

        center.post(name: Notification.Name("Vela.bogus.for.test"), object: nil)

        let event = await withTimeout(nanoseconds: 150_000_000) { await iterator.next() }
        #expect(event == nil) // 名字过滤:无关通知不得产生事件
    }

    // MARK: - 默认实现契约

    @Test func noopInterruptionsFinishImmediately() async {
        let noop = NoopAudioSource()
        var iterator = noop.interruptions.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    @Test func moduleLinks() {}
}

// MARK: - 超时与迭代器装箱助手

/// AsyncStream.Iterator 是 mutating,进 @Sendable 闭包须装箱
final class IteratorBox<T: Sendable>: @unchecked Sendable {
    private var iterator: AsyncStream<T>.Iterator
    init(_ iterator: AsyncStream<T>.Iterator) { self.iterator = iterator }
    func next() async -> T? { await iterator.next() }
}

/// 竞速超时:到期返回 nil(用于断言「无事件」而不挂死测试)
func withTimeout<T: Sendable>(
    nanoseconds: UInt64,
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(nanoseconds: nanoseconds)
            return nil
        }
        let result = await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

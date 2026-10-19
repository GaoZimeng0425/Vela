import Foundation
import Testing
@testable import Transcriber

/// 真 SpeechAnalyzer 收尾(合成 PCM,不碰麦克风)。本机没装 zh-CN 语音资产则跳过。
///
/// 真机回归:冷启动首个 Agent 会话按住 0.66s 即松 → analyzer 零输入 → results 序列永不结束,
/// 旧「1s 上限」等待因 TaskGroup 退出必等子任务而失效 → 浮窗永久停在「🎙 说指令…」,之后热键全被排队。
@Suite("SpeechAnalyzerEngine 收尾")
struct SpeechAnalyzerEngineEndTests {
    /// 起一个真引擎会话;本机不支持 zh-CN 时返回 nil(调用方跳过)。
    private func begin(
        _ samples: [Float],
        finalizer: any WhisperFinalizer = StubWhisperFinalizer()
    ) async throws -> (HybridTranscriber, SpeechAnalyzerEngine)? {
        let engine = SpeechAnalyzerEngine(input: .synthesizedPCM(samples: samples, sampleRate: 16_000))
        let transcriber = HybridTranscriber(engine: engine, finalizer: finalizer)
        do {
            _ = try await transcriber.begin()
        } catch TranscriberError.localeUnsupported {
            return nil
        }
        return (transcriber, engine)
    }

    @Test("零输入会话(按住即松、设备没出声):endAndFinalize 有界返回空终稿,不挂起")
    func zeroInputEndsPromptly() async throws {
        guard let (transcriber, _) = try await begin([]) else { return }
        let final = Box<String>()
        Task { await final.set(try await transcriber.endAndFinalize()) }
        #expect(await waitFor(timeout: 3) { await final.value != nil })
        #expect(await final.value == "")
    }

    @Test("零输入会话直接收尾:不等 results 排空(那条序列永不结束,等只会白耗上限)")
    func zeroInputSkipsResultsDrain() async throws {
        guard let (transcriber, engine) = try await begin([]) else { return }
        _ = try await transcriber.endAndFinalize()
        #expect(await engine.lastEngineError == nil)
    }

    @Test("begin 一返回就收尾(冷启动短按):已采到的音频一个不丢,全部进终稿段")
    func endRightAfterBeginKeepsCapturedAudio() async throws {
        let captured = Box<Int>()
        let finalizer = ClosureWhisperFinalizer { samples, _, tail in
            await captured.set(samples.count)
            return FinalTranscript(text: tail, degraded: false)
        }
        let halfSecond = [Float](repeating: 0.01, count: 8_000)
        guard let (transcriber, _) = try await begin(halfSecond, finalizer: finalizer) else { return }
        _ = try await transcriber.endAndFinalize()
        #expect(await captured.value == 8_000)
    }
}

/// 并发安全的单值容器(收尾挂起时测试仍能按时判红,不拖住整个套件)。
actor Box<Value: Sendable> {
    private(set) var value: Value?
    func set(_ newValue: Value) { value = newValue }
}

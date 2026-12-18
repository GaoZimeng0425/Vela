import Foundation
import Testing
import TestWaits
@testable import Transcriber

/// 真 SpeechAnalyzer 收尾(合成 PCM,不碰麦克风)。本机没装 zh-CN 语音资产则跳过。
///
/// 真机回归:冷启动首个 Agent 会话按住 0.66s 即松 → analyzer 零输入 → results 序列永不结束,
/// 旧「1s 上限」等待因 TaskGroup 退出必等子任务而失效 → 浮窗永久停在「🎙 说指令…」,之后热键全被排队。
@Suite("SpeechAnalyzerEngine 收尾", .timeLimit(.minutes(1)))
struct SpeechAnalyzerEngineEndTests {
    /// 起一个真引擎会话;本机不支持 zh-CN 时返回 nil(调用方跳过)。
    private func begin(
        _ samples: [Float],
        finalizer: any FinalDraftTranscribing = SystemFinalDraft()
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
        // 不挂起由套件时限兜底;返回快慢(3 秒内)是墙钟比较,只在 VELA_PERF_TESTS=1 时查
        let start = ContinuousClock.now
        let text = try await transcriber.endAndFinalize().text
        if ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1" {
            #expect(ContinuousClock.now - start < .seconds(3))
        }
        #expect(text == "")
    }

    @Test("真引擎终稿带字级片段:非空、按时间序、起止有序、拼起来即终稿文本(ADR-0019 第 6 条)")
    func finalCarriesOrderedSegments() async throws {
        guard let speech = try await Self.sayChinese("把这个删掉"),
              let (transcriber, _) = try await begin(speech) else { return }
        let final = try await transcriber.endAndFinalize()
        let segments = try #require(final.segments)
        #expect(segments.count >= 3)  // 字级:五个字至少切出三段(整句一段即退回了段级)
        #expect(segments.map(\.text).joined() == final.text)
        #expect(segments.allSatisfy { $0.start.isFinite && $0.end.isFinite && $0.start <= $0.end })
        #expect(zip(segments, segments.dropFirst()).allSatisfy { $0.start <= $1.start })
    }

    /// 系统 `say` 合成一句中文 → 16k 规范采样;本机合成失败返回 nil(调用方跳过)。
    static func sayChinese(_ text: String) async throws -> [Float]? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Tingting", "-o", url.path, "--data-format=LEI16@16000", text]
        guard (try? say.run()) != nil else { return nil }
        // 等 `say` 退出最多 15 秒(合成一句一般不到 1 秒,首次加载语音资产给足余量):
        // `waitUntilExit()` 阻塞在本线程、不理会取消,`say` 一挂住套件时限也收不回
        let exited = await TestWaits.until(within: .seconds(15)) { !say.isRunning }
        if !exited { say.terminate() }  // 等不到退出:别把它留在后台
        guard exited, say.terminationStatus == 0 else { return nil }
        return try PCM.readCanonicalPCM(url: url)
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
        let finalizer = ClosureFinalDraft { samples, _, tail, _ in
            await captured.set(samples.count)
            return FinalTranscript(text: tail, degraded: false)
        }
        let halfSecond = [Float](repeating: 0.01, count: 8_000)
        guard let (transcriber, _) = try await begin(halfSecond, finalizer: finalizer) else { return }
        _ = try await transcriber.endAndFinalize()
        #expect(await captured.value == 8_000)
    }
}

/// 工单 23:听写专用模块(DictationTranscriber)与通用模块同语义。
/// 本机没装 zh-CN 听写资产则跳过(localeUnsupported)。
@Suite("DictationTranscriber 模块", .timeLimit(.minutes(1)))
struct DictationModuleTests {
    private func begin(
        _ samples: [Float],
        finalizer: any FinalDraftTranscribing = SystemFinalDraft()
    ) async throws -> (HybridTranscriber, SpeechAnalyzerEngine)? {
        let engine = SpeechAnalyzerEngine(
            input: .synthesizedPCM(samples: samples, sampleRate: 16_000),
            module: .dictation)
        let transcriber = HybridTranscriber(engine: engine, finalizer: finalizer)
        do {
            _ = try await transcriber.begin()
        } catch TranscriberError.localeUnsupported {
            return nil
        }
        return (transcriber, engine)
    }

    @Test("零输入会话:dictation 模块同样有界返回空终稿,不挂起")
    func zeroInputEndsPromptly() async throws {
        guard let (transcriber, _) = try await begin([]) else { return }
        // 不挂起由套件时限兜底;返回快慢(3 秒内)是墙钟比较,只在 VELA_PERF_TESTS=1 时查
        let start = ContinuousClock.now
        let text = try await transcriber.endAndFinalize().text
        if ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1" {
            #expect(ContinuousClock.now - start < .seconds(3))
        }
        #expect(text == "")
    }

    @Test("短按保音频:冷启动即松,已采音频一个不丢进终稿段")
    func endRightAfterBeginKeepsCapturedAudio() async throws {
        let captured = Box<Int>()
        let finalizer = ClosureFinalDraft { samples, _, tail, _ in
            await captured.set(samples.count)
            return FinalTranscript(text: tail, degraded: false)
        }
        guard let (transcriber, _) = try await begin([Float](repeating: 0.01, count: 8_000), finalizer: finalizer) else { return }
        _ = try await transcriber.endAndFinalize()
        #expect(await captured.value == 8_000)
    }

    @Test("模块轴:默认 generic;kind 可查")
    func moduleDefaultsToGeneric() async {
        let engine = SpeechAnalyzerEngine(input: .synthesizedPCM(samples: [], sampleRate: 16_000))
        #expect(await engine.moduleKind == .generic)
    }
}

/// 并发安全的单值容器(收尾挂起时测试仍能按时判红,不拖住整个套件)。
actor Box<Value: Sendable> {
    private(set) var value: Value?
    func set(_ newValue: Value) { value = newValue }
}

import Foundation

/// `--selftest asr` 词表自测(工单 I4;验收目标:首字 ≤300ms、终稿 ≤1s)。
///
/// CLI 挂接说明:本票禁改 Package.swift 与 Vela 壳,I7 集成票把 Vela CLI 的
/// `--selftest asr` 参数接到本入口;当前可由宿主进程直接调用 `ASRSelftest.run()`。
/// **不进单测**(需要语音资产/麦克风,属 CLI/真机验证路径)。
///
/// 输入选择(优先级):
/// 1. `wavPath` / 环境变量 `ASR_SELFTEST_WAV`:预录词表 wav 过两段;
/// 2. 交互终端(TTY):麦克风实时说一句,回车结束;
/// 3. 非交互且无 wav:运行时合成 1s PCM(仅验证管道接线与延迟,文本预期为空)。
///
/// 输出:每个部分结果的到达延迟(首个即首字延迟)、终稿延迟、终稿文本与片段时间、degraded 标记。
public enum ASRSelftest {
    public static func run(wavPath: String? = nil) async {
        let path = wavPath ?? ProcessInfo.processInfo.environment["ASR_SELFTEST_WAV"]
        let input: SpeechAnalyzerEngine.Input
        if let path, !path.isEmpty {
            input = .wavFile(URL(fileURLWithPath: path))
        } else if isatty(STDIN_FILENO) == 1 {
            input = .microphone
        } else {
            input = .synthesizedPCM(samples: synthesizedSamples(seconds: 1.0), sampleRate: 16_000)
        }

        print("[asr-selftest] input=\(inputLabel(input)) locale=zh-CN finalizer=SystemFinalDraft(系统定稿直通)")
        if case .microphone = input {
            print("[asr-selftest] 按回车开始说话,再说一句,说完按回车出终稿。")
            _ = readLine()
        }

        let clock = ContinuousClock()
        let metrics = Metrics()
        let engine = SpeechAnalyzerEngine(input: input)
        let transcriber = HybridTranscriber(engine: engine, finalizer: SystemFinalDraft())

        do {
            let beginAt = clock.now
            let stream = try await transcriber.begin()
            let consumer = Task {
                for await partial in stream {
                    let ms = elapsedMs(since: beginAt)
                    let isFirst = await metrics.notePartial(ms)
                    let tag = isFirst ? "ms 首字" : "ms"
                    print("[asr-selftest] partial#\(await metrics.count - 1) (+\(String(format: "%.0f", ms))\(tag)): \(partial.text)")
                }
            }
            // 给实时段时间出部分结果(wav/合成输入立即结束;mic 等用户回车)
            if case .microphone = input {
                _ = readLine()
            } else {
                try? await Task.sleep(for: .milliseconds(1_500))
            }

            let finalBeginAt = clock.now
            let final = try await transcriber.endAndFinalize()
            let finalText = final.text
            let finalMs = elapsedMs(since: finalBeginAt)
            await consumer.value

            let first = await metrics.firstPartialMs.map { String(format: "%.0f", $0) } ?? "n/a"
            print("[asr-selftest] 首字延迟: \(first)ms(目标 ≤300ms;合成/无语音输入为 n/a)")
            print("[asr-selftest] 终稿延迟: \(String(format: "%.0f", finalMs))ms(目标 ≤1000ms)")
            print("[asr-selftest] 终稿: \"\(finalText)\"")
            for segment in final.segments ?? [] {
                print("[asr-selftest]   片段 \(String(format: "%.2f–%.2fs", segment.start, segment.end)): \(segment.text)")
            }
            if let last = await transcriber.lastFinal {
                print("[asr-selftest] degraded=\(last.degraded)(true = 引擎定稿失败,终稿回落未定稿文本)")
            }
            if let engineError = await engine.lastEngineError {
                print("[asr-selftest] 引擎非致命错误: \(engineError)")
            }
        } catch {
            print("[asr-selftest] 失败: \(error)")
        }
    }

    // MARK: - 私有

    /// 自测计时(部分结果计数与首字延迟;并发安全)。
    private actor Metrics {
        private(set) var count = 0
        private(set) var firstPartialMs: Double?

        /// 记录一个部分结果;返回是否为首个。
        func notePartial(_ ms: Double) -> Bool {
            let isFirst = firstPartialMs == nil
            if isFirst { firstPartialMs = ms }
            count += 1
            return isFirst
        }
    }

    static func elapsedMs(since instant: ContinuousClock.Instant) -> Double {
        let duration = instant.duration(to: ContinuousClock.now)
        return Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    /// 低幅正弦+噪声(无语音;仅驱动管道,预期空文本)。
    private static func synthesizedSamples(seconds: Double, sampleRate: Double = 16_000) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { i in
            let t = Double(i) / sampleRate
            let tone = sin(2 * .pi * 220 * t) * 0.03
            let noise = Double.random(in: -0.005...0.005)
            return Float(tone + noise)
        }
    }

    private static func inputLabel(_ input: SpeechAnalyzerEngine.Input) -> String {
        switch input {
        case .microphone: return "microphone"
        case .wavFile(let url): return "wav:\(url.lastPathComponent)"
        case .synthesizedPCM: return "synthesized-pcm"
        }
    }
}

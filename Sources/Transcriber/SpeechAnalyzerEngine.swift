import AudioIn
import AVFoundation
import Foundation
import Speech

/// 实时段:SpeechAnalyzer(Speech 框架新 API)zh-CN 流式部分结果。
///
/// SDK 实查签名(MacOSX27.0.sdk
/// `System/Library/Frameworks/Speech.framework/Modules/Speech.swiftmodule/arm64e-apple-macos.swiftinterface`,
/// 均 `@available(anyAppleOS 26, *)`,本包平台已 .v27,无需 #available):
///
///     final public actor SpeechAnalyzer: Sendable {
///         public convenience init(modules: [any SpeechModule], options: SpeechAnalyzer.Options? = nil)
///         final public func start(inputSequence: some AsyncSequence<AnalyzerInput> & Sendable) async throws
///         final public func finalize(through: CMTime?) async throws
///         final public func finalizeAndFinishThroughEndOfInput() async throws
///         final public func cancelAndFinishNow() async
///         public static func bestAvailableAudioFormat(compatibleWith modules: [any SpeechModule]) async -> AVAudioFormat?
///     }
///     final public class SpeechTranscriber: SpeechModule, LocaleDependentSpeechModule {
///         convenience public init(locale: Locale,
///                                 transcriptionOptions: Set<TranscriptionOption>,   // [.etiquetteReplacements]
///                                 reportingOptions: Set<ReportingOption>,           // [.volatileResults, .fastResults, .alternativeTranscriptions]
///                                 attributeOptions: Set<ResultAttributeOption>)     // [.audioTimeRange, .transcriptionConfidence]
///         final public var results: some Sendable & AsyncSequence<Result, any Error> { get }
///         public struct Result: SpeechModuleResult, Sendable {
///             public let range: CMTimeRange
///             public let resultsFinalizationTime: CMTime
///             public var text: Foundation.AttributedString { get }
///             public let alternatives: [AttributedString]
///         }
///         public static func supportedLocale(equivalentTo locale: Locale) async -> Locale?
///     }
///     extension SpeechModuleResult { public var isFinal: Bool { get } }
///     public struct AnalyzerInput: Sendable {
///         public init(buffer: AVAudioPCMBuffer, bufferStartTime: CMTime?)
///     }
///     extension SpeechAnalyzer {
///         // 文件整段分析(wav selftest 用;finishAfterFile=false 保持流式出部分结果)
///         public convenience init(inputAudioFile: AVAudioFile, modules: [any SpeechModule],
///                                 options: SpeechAnalyzer.Options? = nil, analysisContext: AnalysisContext = .init(),
///                                 finishAfterFile: Bool = false, volatileRangeChangedHandler: ...) async throws
///     }
///
/// 音频来源三选一:`.microphone`(AVAudioEngine 输入 tap;I3/I7 落地后改由 AudioIn 统一供流)、
/// `.wavFile`(`--selftest asr` 预录词表)、`.synthesizedPCM`(运行时合成,无麦克风环境的管道自测)。
///
/// 部分结果合并:按 `range.start` 分槽——已定稿(isFinal)片段锁定,未定稿(volatile)片段
/// 被随后到同槽的定稿结果覆盖;呈现文本 = 全部槽位按时间序拼接(即"实时末值")。
public actor SpeechAnalyzerEngine: RealtimeTranscribingEngine {
    public enum Input: Sendable {
        case microphone
        case wavFile(URL)
        case synthesizedPCM(samples: [Float], sampleRate: Double)
    }

    /// 采样率/格式换算在本模块完成:mic tap 原生格式 → 16k 单声道 Float32(规范格式,供终稿段),
    /// 规范格式 → SpeechAnalyzer.bestAvailableAudioFormat(通常即 16k/1ch/Float32,若不同再转一次)。
    private let input: Input
    private let locale: Locale

    // MARK: 会话状态(beginSession 建立,endSession 清空)
    private var active = false
    private var audioEngine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerConverter: PCM.SerialConverter? // 规范格式 → analyzer 格式(不同才建)
    private var pumpTask: Task<Void, Never>?            // 16k 采样流 → AnalyzerInput
    private var startTask: Task<Void, Never>?           // analyzer.start(inputSequence:)
    private var resultsTask: Task<Void, Never>?         // transcriber.results → 部分结果流
    private var partialContinuation: AsyncStream<PartialTranscript>.Continuation?
    private var pcm: [Float] = []
    private var lockedSegments: [Double: String] = [:]  // key = range.start.seconds
    private var volatileSegments: [Double: String] = [:]
    /// 引擎内部(非致命)错误,诊断用。
    public private(set) var lastEngineError: String?

    public init(input: Input = .microphone, locale: Locale = Locale(identifier: "zh-CN")) {
        self.input = input
        self.locale = locale
    }

    public func beginSession() async throws -> AsyncStream<PartialTranscript> {
        guard !active else { throw TranscriberError.sessionAlreadyActive }
        do {
            try await startEngine()
            active = true
        } catch {
            await teardown() // 抛错不留半启动状态(协议契约)
            throw error
        }
        let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
        partialContinuation = continuation
        return stream
    }

    public func endSession() async -> RealtimeSessionResult {
        guard active else { return RealtimeSessionResult(tail: "", samples: []) }
        active = false

        // 1. 停采集(mic 模式),终结 analyzer 输入流
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
        inputContinuation?.finish()
        inputContinuation = nil

        // 2. 收尾:让 analyzer 定稿到输入末尾(失败只记录,不阻断终稿段)
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            lastEngineError = "finalizeAndFinishThroughEndOfInput: \(error)"
        }

        // 3. 有界等待 results 排空(1s 上限,超时强制取消——终稿段会替换,丢尾部可接受)
        if let results = resultsTask {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await results.value }
                group.addTask { try? await Task.sleep(for: .seconds(1)) }
                await group.next()
                group.cancelAll()
            }
            results.cancel()
            await results.value
        }

        // 4. 出末值并终结部分结果流(endSession 契约:beginSession 的流必终止)
        let tail = mergedText()
        partialContinuation?.finish()
        partialContinuation = nil
        let result = RealtimeSessionResult(
            tail: tail,
            recording: RecordingSession(samples: pcm, sampleRate: PCM.canonicalSampleRate)
        )
        await teardown()
        return result
    }

    // MARK: - 引擎装配

    /// 麦克风授权:undetermined 时主动弹 TCC 询问(macOS 14+ AVAudioEngine 不会自动弹,
    /// 未决状态下静默供零数据)。AppEnvironment 启动时预调一次,会话开始前再做硬闸。
    public static func ensureMicPermission() async -> Bool {
        let status = await AVAudioApplication.shared.recordPermission
        switch status {
        case .granted: return true
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        case .denied: return false
        @unknown default: return false
        }
    }

    private func startEngine() async throws {
        pcm = []
        lockedSegments = [:]
        volatileSegments = [:]

        guard await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw TranscriberError.localeUnsupported(locale.identifier)
        }
        // volatileResults = 流式部分结果;fastResults = 低延迟优先
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )

        switch input {
        case .microphone:
            guard await Self.ensureMicPermission() else {
                throw TranscriberError.speechEngineFailed(
                    underlying: "麦克风权限被拒绝(系统设置 → 隐私与安全性 → 麦克风 → Vela)")
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let (pcmStream, pcmContinuation) = AsyncStream<[Float]>.makeStream()
            try startMicFeed(into: pcmContinuation)
            try await startResultsPipeline(analyzer: analyzer, transcriber: transcriber)
            pumpTask = Task { [weak self] in
                for await chunk in pcmStream {
                    await self?.ingest(chunk)
                }
            }

        case .wavFile(let url):
            // 文件整段交给 analyzer(保持流式出部分结果,不 finishAfterFile);PCM 规范化后供终稿段
            let file = try AVAudioFile(forReading: url)
            let analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [transcriber], finishAfterFile: false)
            pcm = try PCM.readCanonicalPCM(url: url)
            try await startResultsPipeline(analyzer: analyzer, transcriber: transcriber)

        case .synthesizedPCM(let samples, let sampleRate):
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            try await startResultsPipeline(analyzer: analyzer, transcriber: transcriber)
            feedChunked(PCM.resample(samples, from: sampleRate))
        }
    }

    /// mic:AVAudioEngine 输入 tap → 16k 规范化 Float 块 → pcmContinuation。
    /// 注:这里由本模块自持输入会话;I3(AudioIn 单会话多消费者)落地后在集成票改为从 AudioIn 供流。
    private func startMicFeed(into pcmContinuation: AsyncStream<[Float]>.Continuation) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let nativeFormat = inputNode.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            throw TranscriberError.speechEngineFailed(
                underlying: "no audio input device (inputNode format \(nativeFormat))")
        }
        guard let toCanonical = PCM.SerialConverter(from: nativeFormat, to: PCM.canonicalFormat()) else {
            throw TranscriberError.speechEngineFailed(
                underlying: "cannot build converter \(nativeFormat) → 16k/1ch/Float32")
        }

        do {
            // macOS 27 新签名(installTapOnBus:bufferSize:format:error:block:,NS_REFINED_FOR_SWIFT):
            // throws + 尾随闭包;旧 installTap(onBus:bufferSize:format:block:) 已弃用
            try inputNode.installTap(onBus: 0, bufferSize: 2048, format: nativeFormat) { buffer, _ in
                // tap 回调由引擎单线程顺序派发;转换后送 AsyncStream(保序、线程安全)
                if let floats = toCanonical.floats(from: buffer) {
                    pcmContinuation.yield(floats)
                }
            }
        } catch {
            throw TranscriberError.speechEngineFailed(underlying: "installTap: \(error)")
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw TranscriberError.speechEngineFailed(underlying: "AVAudioEngine.start: \(error)")
        }
        audioEngine = engine
    }

    /// 装配 analyzer 输入流(mic/合成模式)与 results 消费(所有模式)。
    private func startResultsPipeline(analyzer: SpeechAnalyzer, transcriber: SpeechTranscriber) async throws {
        self.analyzer = analyzer

        // analyzer 期望格式(通常即 16k/1ch/Float32;不同则建 规范→analyzer 转换器)
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            ?? PCM.canonicalFormat()
        if analyzerFormat != PCM.canonicalFormat() {
            analyzerConverter = PCM.SerialConverter(from: PCM.canonicalFormat(), to: analyzerFormat)
        }

        if case .wavFile = input {
            // 文件模式:音频已绑定 AVAudioFile,无输入流可喂
        } else {
            let (inputStream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.inputContinuation = inputContinuation
            startTask = Task { [weak self, analyzer, inputStream] in
                do {
                    try await analyzer.start(inputSequence: inputStream)
                } catch {
                    await self?.recordEngineError("analyzer.start: \(error)")
                }
            }
        }

        resultsTask = Task { [weak self, transcriber] in
            do {
                for try await result in transcriber.results {
                    await self?.apply(result)
                }
            } catch {
                await self?.recordEngineError("transcriber.results: \(error)")
            }
        }
    }

    // MARK: - 采样入账

    /// 16k 块入账:累积整段 PCM(终稿段用)+ 喂 analyzer(mic 经 pumpTask,合成经 feedChunked)。
    private func ingest(_ chunk: [Float]) {
        pcm += chunk
        guard let continuation = inputContinuation else { return }
        if let converter = analyzerConverter {
            // 规范格式 → analyzer 格式(罕见路径)
            if let src = PCM.buffer(from: chunk, format: PCM.canonicalFormat()),
               let out = converter.convert(src) {
                continuation.yield(AnalyzerInput(buffer: out, bufferStartTime: nil))
            }
        } else if let buffer = PCM.buffer(from: chunk, format: PCM.canonicalFormat()) {
            continuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: nil))
        }
    }

    /// 整段(已规范化)采样分块喂入;同时入账整段 PCM。
    private func feedChunked(_ samples: [Float]) {
        pcm += samples
        var index = samples.startIndex
        while index < samples.endIndex {
            let end = samples.index(index, offsetBy: 4096, limitedBy: samples.endIndex) ?? samples.endIndex
            let chunk = Array(samples[index..<end])
            if let converter = analyzerConverter,
               let src = PCM.buffer(from: chunk, format: PCM.canonicalFormat()),
               let out = converter.convert(src) {
                inputContinuation?.yield(AnalyzerInput(buffer: out, bufferStartTime: nil))
            } else if let buffer = PCM.buffer(from: chunk, format: PCM.canonicalFormat()) {
                inputContinuation?.yield(AnalyzerInput(buffer: buffer, bufferStartTime: nil))
            }
            index = end
        }
    }

    // MARK: - 部分结果合并

    private func apply(_ result: SpeechTranscriber.Result) {
        let text = String(result.text.characters)
        let slot = result.range.start.seconds
        if result.isFinal {
            lockedSegments[slot] = text
            volatileSegments.removeValue(forKey: slot)
        } else if lockedSegments[slot] == nil {
            volatileSegments[slot] = text // 已定稿槽位不被易变结果回退
        }
        partialContinuation?.yield(PartialTranscript(text: mergedText(), isFinal: false))
    }

    /// 实时末值 = 全部槽位(定稿优先)按音频时间序拼接。
    private func mergedText() -> String {
        Set(lockedSegments.keys).union(volatileSegments.keys)
            .sorted()
            .compactMap { lockedSegments[$0] ?? volatileSegments[$0] }
            .joined()
    }

    // MARK: - 清理

    private func recordEngineError(_ message: String) {
        lastEngineError = message
    }

    private func teardown() async {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        inputContinuation?.finish()
        inputContinuation = nil
        analyzerConverter = nil
        pumpTask?.cancel()
        pumpTask = nil
        startTask?.cancel()
        startTask = nil
        resultsTask?.cancel()
        resultsTask = nil
        if let analyzer {
            await analyzer.cancelAndFinishNow()
        }
        analyzer = nil
        partialContinuation?.finish()
        partialContinuation = nil
    }
}

import AudioIn
import AVFoundation
import Foundation
import Speech
import Synchronization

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
/// 部分结果合并见 `TranscriptMerger`:同一段音频的结果按时间区间重叠互相顶替(定稿锁定、
/// 易变被覆盖),呈现文本 = 全部段按时间序拼接(即"实时末值")。每段存成带时间的片段
/// (模块开 `.audioTimeRange`,中文一字一段;见 `SegmentTiming`),会话末随末值交出(ADR-0019 第 6 条)。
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
    /// 转写模块种类(工单 23):generic = SpeechTranscriber 现状;dictation = 听写专用模块
    public let moduleKind: TranscriberModuleKind
    /// 麦克风电平(界面画波形用;nil = 不测)
    private let levelMeter: AudioLevelMeter?
    /// 希望识别器偏向的词(`AnalysisContext.contextualStrings`);空 = 不给
    private let contextualStrings: [String]

    // MARK: 会话状态(beginSession 建立,endSession 清空)

    private var active = false
    private var audioEngine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerConverter: PCM.SerialConverter? // 规范格式 → analyzer 格式(不同才建)
    private var pcmContinuation: AsyncStream<[Float]>.Continuation? // 泵入口(mic tap / 合成输入写这里)
    private var pumpTask: Task<Void, Never>? // 16k 采样流 → AnalyzerInput
    private var startTask: Task<Void, Never>? // analyzer.start(inputSequence:)
    private var resultsTask: Task<Void, Never>? // transcriber.results → 部分结果流
    private var partialContinuation: AsyncStream<PartialTranscript>.Continuation?
    private var pcm: [Float] = []
    private var merger = TranscriptMerger()
    /// 引擎内部(非致命)错误,诊断用。
    public private(set) var lastEngineError: String?

    public init(
        input: Input = .microphone,
        locale: Locale = Locale(identifier: "zh-CN"),
        module: TranscriberModuleKind = .generic,
        levelMeter: AudioLevelMeter? = nil,
        contextualStrings: [String] = []
    ) {
        self.input = input
        self.locale = locale
        self.moduleKind = module
        self.levelMeter = levelMeter
        self.contextualStrings = contextualStrings
    }

    /// 正在用的识别器手里的词表,从系统对象上读回来(没有会话时为空)。
    var activeContextualStrings: [String] {
        get async { await analyzer?.context.contextualStrings[.general] ?? [] }
    }

    public func beginSession() async throws -> AsyncStream<PartialTranscript> {
        guard !active else { throw TranscriberError.sessionAlreadyActive }
        let pressedAt = ContinuousClock.now
        do {
            try await startEngine()
            active = true
        } catch {
            await teardown() // 抛错不留半启动状态(协议契约)
            throw error
        }
        if case .microphone = input {
            sessionCount += 1
            let ms = Self.elapsedMs(since: pressedAt)
            Self.dbg("会话就绪 \(String(format: "%.0f", ms))ms(第 \(sessionCount) 次按下;冷/热与预热效果对比用)")
        }
        let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
        partialContinuation = continuation
        return stream
    }

    public func endSession() async -> RealtimeSessionResult {
        guard active else { return RealtimeSessionResult(tail: "", samples: []) }

        active = false

        // 1. 停采集,泵里已采到的块全部入账并喂给 analyzer,再终结 analyzer 输入流
        //    (冷启动 begin 慢,一返回就松键时块全排在泵里——不排空则整句丢失、analyzer 零输入)
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
        levelMeter?.reset()
        pcmContinuation?.finish()
        pcmContinuation = nil
        await pumpTask?.value
        pumpTask = nil
        inputContinuation?.finish()
        inputContinuation = nil

        // 2. 定稿 + 等 results 排空;零输入(按住即松、设备没出声)跳过:那时 results 序列永不结束
        var finalization = SystemFinalization.finalized
        if !pcm.isEmpty {
            finalization = await finalizeResults()
        }

        // 3. 出末值并终结部分结果流(endSession 契约:beginSession 的流必终止)
        let segments = mergedSegments()
        partialContinuation?.finish()
        partialContinuation = nil
        let result = RealtimeSessionResult(
            tail: segments.map(\.text).joined(),
            segments: segments,
            recording: RecordingSession(samples: pcm, sampleRate: PCM.canonicalSampleRate),
            finalization: finalization
        )
        await teardown()
        return result
    }

    /// 让 analyzer 定稿到输入末尾(失败只记录不抛,由返回值如实上报),再有界等待 results 排空
    /// (1s 上限,超时不再等——终稿段会替换,丢尾部可接受;teardown 取消它)。
    /// 返回定稿结局:degraded = finalize 出错或超时,末值里可能含未定稿文本(工单 03)。
    private func finalizeResults() async -> SystemFinalization {
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            lastEngineError = "finalizeAndFinishThroughEndOfInput: \(error)"
            return .degraded
        }
        if let results = resultsTask, !(await Self.completes(results, within: .seconds(1))) {
            lastEngineError = "transcriber.results 1s 内未排空,已放弃等待"
            return .degraded
        }
        return .finalized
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
        merger = TranscriptMerger()

        let module = try await makeModule()

        switch input {
        case .microphone:
            guard await Self.ensureMicPermission() else {
                throw TranscriberError.speechEngineFailed(
                    underlying: "麦克风权限被拒绝(系统设置 → 隐私与安全性 → 麦克风 → Vela)")
            }
            let analyzer = try await makeStreamAnalyzer(module)
            let (pcmStream, pcmContinuation) = openPCMFeed()
            try startMicFeed(into: pcmContinuation)
            try await startResultsPipeline(analyzer: analyzer, module: module)
            startPump(pcmStream)

        case .wavFile(let url):
            // 文件整段交给 analyzer(保持流式出部分结果,不 finishAfterFile);PCM 规范化后供终稿段
            let file = try AVAudioFile(forReading: url)
            let analyzer = try await SpeechAnalyzer(
                inputAudioFile: file, modules: [module.anyModule], analysisContext: makeContext(), finishAfterFile: false)
            pcm = try PCM.readCanonicalPCM(url: url)
            try await startResultsPipeline(analyzer: analyzer, module: module)

        case .synthesizedPCM(let samples, let sampleRate):
            // 与 mic 同路进泵:收尾时序与真机一致(begin 一返回就收尾 = 冷启动短按)
            let analyzer = try await makeStreamAnalyzer(module)
            let (pcmStream, pcmContinuation) = openPCMFeed()
            Self.yieldChunked(PCM.resample(samples, from: sampleRate), into: pcmContinuation)
            try await startResultsPipeline(analyzer: analyzer, module: module)
            startPump(pcmStream)
        }
    }

    private func makeContext() -> AnalysisContext {
        let context = AnalysisContext()
        if !contextualStrings.isEmpty { context.contextualStrings[.general] = contextualStrings }
        return context
    }

    /// 流式输入用的 analyzer:词表要在 `start` 之前设好。
    private func makeStreamAnalyzer(_ module: ModuleHandle) async throws -> SpeechAnalyzer {
        let analyzer = SpeechAnalyzer(modules: [module.anyModule])
        if !contextualStrings.isEmpty { try await analyzer.setContext(makeContext()) }
        return analyzer
    }

    /// 按模块种类构造转写模块(会话与预热共用;预热自动对应 moduleKind,工单 19/06)。
    private func makeModule() async throws -> ModuleHandle {
        switch moduleKind {
        case .generic:
            guard await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
                throw TranscriberError.localeUnsupported(locale.identifier)
            }
            // volatileResults = 流式部分结果;fastResults = 低延迟优先;audioTimeRange = 字级时间(ADR-0019)
            return .generic(SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange]
            ))
        case .dictation:
            guard await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil else {
                throw TranscriberError.localeUnsupported(locale.identifier)
            }
            // 工单 23:听写专用模块,按住说话的短句场景——shortForm 提示 + 标点 +
            // volatileResults 流式;frequentFinalization 对齐原 fastResults 的低延迟定位
            // (DictationTranscriber 无 fastResults);定制词表(SFSpeechLanguageModel)留工单 07。
            return .dictation(DictationTranscriber(
                locale: locale,
                contentHints: [.shortForm],
                transcriptionOptions: [.punctuation],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [.audioTimeRange]
            ))
        }
    }

    // MARK: - 预热(工单 19)

    private static func elapsedMs(since instant: ContinuousClock.Instant) -> Double {
        let d = instant.duration(to: .now)
        return Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
    }

    private static func dbg(_ message: @autoclosure () -> String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-asr] \(message())\n".data(using: .utf8)!)
        }
    }

    private var prewarmTask: Task<Void, Never>?
    /// 持有预热 analyzer 保模型常驻(modelRetention = .processLifetime;不占麦)。
    private var retentionAnalyzer: SpeechAnalyzer?
    private var sessionCount = 0

    /// 启动后台预热:语言支持查询、模块构造(模型加载)、analyzer 预备(prepareToAnalyze)。
    /// 不开麦、不阻塞、失败静默(会话照旧现做);幂等。预热与首个会话竞态无害——
    /// 会话自建 analyzer,预热只影响「模型是否已在内存」。
    public func prewarm() {
        guard prewarmTask == nil else { return }
        prewarmTask = Task {
            guard await Self.ensureMicPermission() else { return }
            do {
                let module = try await makeModule()
                let analyzer = SpeechAnalyzer(
                    modules: [module.anyModule],
                    options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime)
                )
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.anyModule])
                try await analyzer.prepareToAnalyze(in: format)
                retentionAnalyzer = analyzer
            } catch {
                // 预热失败不影响会话:下次会话现做全部准备
            }
        }
    }

    /// 16k 采样泵入口:mic tap / 合成输入先写这里,泵再入账并喂 analyzer。
    private func openPCMFeed() -> (AsyncStream<[Float]>, AsyncStream<[Float]>.Continuation) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        pcmContinuation = continuation
        return (stream, continuation)
    }

    private func startPump(_ pcmStream: AsyncStream<[Float]>) {
        pumpTask = Task { [weak self] in
            for await chunk in pcmStream {
                await self?.ingest(chunk)
            }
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
            let meter = levelMeter
            try inputNode.installTap(onBus: 0, bufferSize: 2048, format: nativeFormat) { buffer, _ in
                // tap 回调由引擎单线程顺序派发;转换后送 AsyncStream(保序、线程安全)
                if let floats = toCanonical.floats(from: buffer) {
                    meter?.record(floats)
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
    private func startResultsPipeline(analyzer: SpeechAnalyzer, module: ModuleHandle) async throws {
        self.analyzer = analyzer

        // analyzer 期望格式(通常即 16k/1ch/Float32;不同则建 规范→analyzer 转换器)
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.anyModule])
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

        resultsTask = Task { [weak self, module] in
            do {
                // 两模块的 Result 都满足 SpeechModuleResult(isFinal 来自协议扩展),但 text
                // 在各自具体类型上、results 序列类型也不同——抽取闭包映射后走同一消费循环
                switch module {
                case .generic(let transcriber):
                    try await self?.consume(transcriber.results) { ($0.text, $0.range, $0.isFinal) }
                case .dictation(let transcriber):
                    try await self?.consume(transcriber.results) { ($0.text, $0.range, $0.isFinal) }
                }
            } catch {
                await self?.recordEngineError("transcriber.results: \(error)")
            }
        }
    }

    /// results 序列 → 合并器;两模块共用(抽取闭包只留类型差异)。
    private func consume<Results: AsyncSequence>(
        _ results: Results,
        extract: (Results.Element) -> (text: AttributedString, range: CMTimeRange, isFinal: Bool)
    ) async throws {
        for try await element in results {
            guard !Task.isCancelled else { break } // 收尾超时被弃的旧会话:迟到结果不能写进下一会话
            let piece = extract(element)
            apply(text: piece.text, range: piece.range, isFinal: piece.isFinal)
        }
    }

    /// 模块句柄:持有本次会话的转写模块(SpeechModule 族,喂 analyzer / 查音频格式 / 读 results)。
    private enum ModuleHandle {
        case generic(SpeechTranscriber)
        case dictation(DictationTranscriber)

        var anyModule: any SpeechModule {
            switch self {
            case .generic(let transcriber): transcriber
            case .dictation(let transcriber): transcriber
            }
        }
    }

    // MARK: - 采样入账

    /// 16k 块入账(泵调用):累积整段 PCM(终稿段用)+ 喂 analyzer。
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

    /// 整段(已规范化)采样按 4096 分块写入泵。
    private static func yieldChunked(_ samples: [Float], into continuation: AsyncStream<[Float]>.Continuation) {
        for start in stride(from: 0, to: samples.count, by: 4096) {
            continuation.yield(Array(samples[start..<min(start + 4096, samples.count)]))
        }
    }

    // MARK: - 部分结果合并

    private func apply(text: AttributedString, range: CMTimeRange, isFinal: Bool) {
        let segments = SegmentTiming.segments(of: text, in: range)
        // 原始结果形态(定稿?区间?带不带字级时间?)是合并规则的依据,调试时逐条打出来
        Self.dbg(String(format: "result final=%@ range=%.2f–%.2f timed=%@ text=%@",
                        isFinal ? "y" : "n", range.start.seconds, range.end.seconds,
                        text.runs.contains { $0.audioTimeRange != nil } ? "y" : "n", String(text.characters)))
        merger.apply(segments, start: range.start.seconds, end: range.end.seconds, isFinal: isFinal)
        partialContinuation?.yield(PartialTranscript(text: merger.text, isFinal: false))
    }

    /// 全部段按音频时间序排列的片段。
    private func mergedSegments() -> [TranscriptSegment] {
        merger.segments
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
        levelMeter?.reset()
        inputContinuation?.finish()
        inputContinuation = nil
        analyzerConverter = nil
        pcmContinuation?.finish()
        pcmContinuation = nil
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

// MARK: - 有界等待

extension SpeechAnalyzerEngine {
    /// `task` 在 `timeout` 内结束 → true;超时 → false,且不再等它。
    ///
    /// 不能用 TaskGroup 竞赛:组退出前必等全部子任务,而 `await task.value` 不响应取消,
    /// 被等的任务永不结束时「上限」形同虚设(零输入会话的 results 序列即永不结束)。
    private static func completes(_ task: Task<Void, Never>, within timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                once.resume(false)
            }
            Task {
                await task.value
                once.resume(true)
                timer.cancel()
            }
        }
    }
}

/// 只恢复一次的续体:先到者赢,后到者忽略。
private final class ResumeOnce: Sendable {
    private let continuation: Mutex<CheckedContinuation<Bool, Never>?>

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ value: Bool) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }
}

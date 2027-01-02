import AudioIn

/// HybridTranscriber 编排错误。
public enum TranscriberError: Error, Sendable, CustomStringConvertible {
    /// begin() 在上一会话 endAndFinalize 之前再次调用
    case sessionAlreadyActive
    /// SpeechAnalyzer 不支持该 locale(如系统未装 zh-CN 语音资产)
    case localeUnsupported(String)
    /// SpeechAnalyzer/音频引擎启动失败
    case speechEngineFailed(underlying: String)

    public var description: String {
        switch self {
        case .sessionAlreadyActive:
            return "transcriber session already active; call endAndFinalize() first"
        case .localeUnsupported(let id):
            return "locale \(id) not supported by SpeechTranscriber (check AssetInventory)"
        case .speechEngineFailed(let underlying):
            return "speech engine failed: \(underlying)"
        }
    }
}

/// 实时段时间线终态(供终稿段使用)。
public struct RealtimeSessionResult: Sendable {
    /// 实时段**末值**:全部已定稿片段 + 最新未定稿片段,按音频时间序合并的完整文本。
    public let tail: String
    /// 末值按引擎识别段切开的片段(按时间序,拼起来即 `tail`);ADR-0019 第 6 条。
    public let segments: [TranscriptSegment]
    /// 本会话整段 PCM(16kHz 单声道 Float32,与 AudioIn 的 RecordingSession 约定一致)。
    public let recording: RecordingSession
    /// 引擎在会话末的定稿结局(工单 03):finalized = tail 全部已定稿;
    /// degraded = finalize 出错/超时,tail 含未定稿文本,直通终稿应标降级。
    public let finalization: SystemFinalization
    /// 录音第一个采样的系统开机时刻(秒;nil = 不是麦克风来的)
    public let startedAt: Double?

    public init(
        tail: String, segments: [TranscriptSegment] = [], recording: RecordingSession,
        finalization: SystemFinalization = .finalized, startedAt: Double? = nil
    ) {
        self.tail = tail
        self.segments = segments
        self.recording = recording
        self.finalization = finalization
        self.startedAt = startedAt
    }
}

/// 实时段引擎定稿结局(工单 03):终稿段据此(在直通实现里)决定降级标记。
public enum SystemFinalization: Sendable, Equatable {
    case finalized
    case degraded
}

/// 实时段引擎:SpeechAnalyzer(zh-CN)流式部分结果的抽象。
/// 真实现见 `SpeechAnalyzerEngine`;单测注入假实现(FakeRealtimeEngine)。
///
/// 契约:
/// - `beginSession` 开始一次会话并返回部分结果流;**同一引擎顺序复用**,不可并发开会话;
/// - `endSession` 停止采集、**保证** beginSession 返回的流终止(排空缓冲后 finish),
///   并返回实时末值与整段 PCM;
/// - `beginSession` 抛错时引擎须自行清理,不留半启动状态。
public protocol RealtimeTranscribingEngine: Sendable {
    func beginSession() async throws -> AsyncStream<PartialTranscript>
    func endSession() async -> RealtimeSessionResult
    /// 启动后台预热(工单 19):必须是协议要求才有动态分派;默认无操作,真引擎覆盖(不占麦)。
    func prewarm() async
}

public extension RealtimeTranscribingEngine {
    func prewarm() async {}
}

public extension RealtimeSessionResult {
    /// 便捷构造(测试/组装用,直接给原始采样,不触 AudioIn 类型)。
    init(tail: String, segments: [TranscriptSegment] = [], samples: [Float], sampleRate: Double = 16_000,
         finalization: SystemFinalization = .finalized, startedAt: Double? = nil) {
        self.init(tail: tail, segments: segments,
                  recording: RecordingSession(samples: samples, sampleRate: sampleRate),
                  finalization: finalization, startedAt: startedAt)
    }
}

/// 混合两段式转写(spec §4.4;ADR-0005):
/// 1. 按住期间:实时段引擎(SpeechAnalyzer zh-CN)流式吐 `PartialTranscript`;
/// 2. 松手 `endAndFinalize`:停实时段,把**整段 PCM + 实时末值(连同片段时间)+ 系统定稿状态**交给终稿段
///    (`FinalDraftTranscribing`,第一版装 `SystemFinalDraft` 直通),终稿**整体替换**部分结果
///    (替换语义由消费端执行:丢弃全部 partial,采用返回值)。
///
/// 语义保证:
/// - `endAndFinalize` 返回后 begin 流**必然已终止**(编排层 await 排空中继);
/// - 消费者提前取消 begin 流不影响 `endAndFinalize` 正常出终稿;
/// - 空音频(零采样)返回空终稿(`FinalTranscript.empty`)不抛错,且不调用 finalizer(真 whisper 对空输入行为不定,
///   契约在编排层保证);
/// - `lastFinal` 记录最近一次终稿结果;`degraded == true` = 终稿降级(工单 03:引擎定稿失败、
///   回落未定稿文本——由终稿段实现如实标注)。
public actor HybridTranscriber: Transcribing {
    private let engine: any RealtimeTranscribingEngine
    private let finalizer: any FinalDraftTranscribing

    private var relayTask: Task<Void, Never>?
    private var inSession = false

    /// 最近一次终稿(状态浮窗/测试观察 degraded 用)。
    public private(set) var lastFinal: FinalTranscript?

    public init(engine: any RealtimeTranscribingEngine, finalizer: any FinalDraftTranscribing) {
        self.engine = engine
        self.finalizer = finalizer
    }

    /// 透传预热到引擎(工单 19):模型/语言资产后台就绪,会话按下即用。
    public func prewarm() async {
        await engine.prewarm()
    }

    public func begin() async throws -> AsyncStream<PartialTranscript> {
        guard !inSession else { throw TranscriberError.sessionAlreadyActive }
        // 引擎可能抛 locale/权限/设备错误——此时会话未建立,保持 inSession = false
        let engineStream = try await engine.beginSession()
        inSession = true
        lastFinal = nil

        let (stream, continuation) = AsyncStream<PartialTranscript>.makeStream()
        // 中继:引擎流 → 消费者流。engine 流由 endSession 终结,中继排空后 finish 消费者流。
        let relay = Task {
            for await partial in engineStream {
                continuation.yield(partial)
            }
            continuation.finish()
        }
        relayTask = relay
        // 消费者提前离场 → 停止拉取引擎流(引擎本身继续运行,等 endSession 收尾)
        continuation.onTermination = { @Sendable _ in
            relay.cancel()
        }
        return stream
    }

    public func endAndFinalize() async throws -> FinalTranscript {
        guard inSession else { return .empty } // 未 begin 的 end:按空会话处理,不抛错
        inSession = false

        // 1. 停实时段:引擎停止采集并终结自己的部分结果流
        let ended = await engine.endSession()

        // 2. 等中继排空并 finish 消费者流 → endAndFinalize 返回后 begin 流必已终止。
        //    消费者已取消时 onTermination 已 cancel 中继,await 立即返回。
        let relay = relayTask
        relayTask = nil
        await relay?.value

        // 3. 空音频:直接给空终稿,不进 finalizer(空音频 "" 不抛错的契约在编排层)
        guard !ended.recording.samples.isEmpty else {
            lastFinal = .empty
            return .empty
        }

        // 4. 终稿段(直通/重解码由装配决定),整体替换部分结果
        let outcome = try await finalizer.finalize(
            recording: ended.recording, realtimeTail: ended.tail, realtimeSegments: ended.segments,
            systemFinalization: ended.finalization)
            .with(audio: RecordedAudio(samples: ended.recording.samples, sampleRate: ended.recording.sampleRate),
                  startedAt: ended.startedAt)
        lastFinal = FinalTranscript(text: outcome.text, degraded: outcome.degraded, segments: outcome.segments) // 不长期持有录音
        return outcome
    }
}

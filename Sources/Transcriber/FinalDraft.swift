import AudioIn

/// 带时间的转写片段(ADR-0019 第 6 条):指点手势按时间与话语对齐用。
/// 时间单位秒,原点 = 本会话录音的第一个采样(与 `RecordingSession.samples` 同一时间轴)。
public struct TranscriptSegment: Sendable, Equatable, Codable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// 一句话的原始录音(会话记录存档用,ADR-0020)。
public struct RecordedAudio: Sendable {
    /// 单声道 Float32 采样
    public let samples: [Float]
    public let sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

/// 终稿段结果(ADR-0005 两段式第二段)。
public struct FinalTranscript: Sendable, Equatable {
    public let text: String
    /// true = 终稿降级(工单 03 口径:直通终稿时 = 引擎定稿失败,终稿回落为未定稿的实时末值;
    /// 重解码式实现不依赖系统定稿,正常不出降级);false = 系统定稿或重解码的权威终稿。
    public let degraded: Bool
    /// 按时间序的片段(ADR-0019 第 6 条);nil = 该终稿实现不提供时间。
    /// 直通实现填系统识别段的时间;重解码实现可填词级。
    public let segments: [TranscriptSegment]?
    /// 这句话的原始录音(编排层附上,供会话记录存档);不参与相等比较
    public let audio: RecordedAudio?

    /// 录音第一个采样的系统开机时刻(秒;nil = 不知道,比如文件输入):片段时间的原点落在哪
    public let startedAt: Double?

    public init(text: String, degraded: Bool, segments: [TranscriptSegment]? = nil, audio: RecordedAudio? = nil,
                startedAt: Double? = nil) {
        self.text = text
        self.degraded = degraded
        self.segments = segments
        self.audio = audio
        self.startedAt = startedAt
    }

    /// 附上录音(终稿段实现不必关心录音,由编排层统一附加)。
    public func with(audio: RecordedAudio, startedAt: Double? = nil) -> FinalTranscript {
        FinalTranscript(text: text, degraded: degraded, segments: segments, audio: audio,
                        startedAt: startedAt ?? self.startedAt)
    }

    public static func == (lhs: FinalTranscript, rhs: FinalTranscript) -> Bool {
        lhs.text == rhs.text && lhs.degraded == rhs.degraded && lhs.segments == rhs.segments
    }

    /// 空终稿(空音频/未开会话)。
    public static let empty = FinalTranscript(text: "", degraded: false, segments: [])
}

/// 终稿段协议(ADR-0005 两段式第二段;工单 03 去 whisper 化,中立命名):
/// 整段录音 + 实时末值 + 系统定稿状态 → 终稿。可替换——第一版装 `SystemFinalDraft` 直通,
/// 以后的重解码方案(whisper.cpp、NemoNoise 管道、云端)作为新实现换入,编排不变。
/// `realtimeTail` 供直通与终稿对照;`realtimeSegments` 是末值按时间切的片段(直通实现原样带出);
/// `systemFinalization` 告知实时段引擎定稿是否成功(重解码实现可无视,直通实现据此标降级)。
public protocol FinalDraftTranscribing: Sendable {
    func finalize(
        recording: RecordingSession, realtimeTail: String, realtimeSegments: [TranscriptSegment],
        systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript
}

/// 直通实现(工单 03 第一版默认装配):终稿 = 系统识别在会话结束时 finalize 出的定稿。
/// 引擎定稿失败时如实标降级——终稿回落为未定稿的实时末值,由状态浮窗/日志呈现。
public struct SystemFinalDraft: FinalDraftTranscribing {
    public init() {}

    public func finalize(
        recording: RecordingSession, realtimeTail: String, realtimeSegments: [TranscriptSegment],
        systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript {
        FinalTranscript(
            text: realtimeTail, degraded: systemFinalization == .degraded, segments: realtimeSegments)
    }
}

/// 闭包式终稿段:单测与组装注入用(闭包只收原始值,调用方无需依赖 AudioIn 模块;
/// 片段时间不进闭包,需要时由闭包自行在返回值里给出)。
public struct ClosureFinalDraft: FinalDraftTranscribing {
    public typealias Body = @Sendable (
        _ samples: [Float], _ sampleRate: Double, _ realtimeTail: String,
        _ systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript

    private let body: Body

    public init(_ body: @escaping Body) {
        self.body = body
    }

    public func finalize(
        recording: RecordingSession, realtimeTail: String, realtimeSegments: [TranscriptSegment],
        systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript {
        try await body(recording.samples, recording.sampleRate, realtimeTail, systemFinalization)
    }
}

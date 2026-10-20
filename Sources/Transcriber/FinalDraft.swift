import AudioIn

/// 终稿段结果(ADR-0005 两段式第二段)。
public struct FinalTranscript: Sendable, Equatable {
    public let text: String
    /// true = 终稿降级(工单 03 口径:直通终稿时 = 引擎定稿失败,终稿回落为未定稿的实时末值;
    /// 重解码式实现不依赖系统定稿,正常不出降级);false = 系统定稿或重解码的权威终稿。
    public let degraded: Bool

    public init(text: String, degraded: Bool) {
        self.text = text
        self.degraded = degraded
    }
}

/// 终稿段协议(ADR-0005 两段式第二段;工单 03 去 whisper 化,中立命名):
/// 整段录音 + 实时末值 + 系统定稿状态 → 终稿。可替换——第一版装 `SystemFinalDraft` 直通,
/// 以后的重解码方案(whisper.cpp、NemoNoise 管道、云端)作为新实现换入,编排不变。
/// `realtimeTail` 供直通与终稿对照;`systemFinalization` 告知实时段引擎定稿是否成功
/// (重解码实现可无视,直通实现据此标降级)。
public protocol FinalDraftTranscribing: Sendable {
    func finalize(
        recording: RecordingSession, realtimeTail: String, systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript
}

/// 直通实现(工单 03 第一版默认装配):终稿 = 系统识别在会话结束时 finalize 出的定稿。
/// 引擎定稿失败时如实标降级——终稿回落为未定稿的实时末值,由状态浮窗/日志呈现。
public struct SystemFinalDraft: FinalDraftTranscribing {
    public init() {}

    public func finalize(
        recording: RecordingSession, realtimeTail: String, systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript {
        FinalTranscript(text: realtimeTail, degraded: systemFinalization == .degraded)
    }
}

/// 闭包式终稿段:单测与组装注入用(闭包只收原始值,调用方无需依赖 AudioIn 模块)。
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
        recording: RecordingSession, realtimeTail: String, systemFinalization: SystemFinalization
    ) async throws -> FinalTranscript {
        try await body(recording.samples, recording.sampleRate, realtimeTail, systemFinalization)
    }
}

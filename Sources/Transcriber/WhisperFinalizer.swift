import AudioIn

/// 终稿段结果(ADR-0005 两段式第二段)。
public struct FinalTranscript: Sendable, Equatable {
    public let text: String
    /// true = 终稿**降级**为实时段末值(whisper.cpp 未接入,见 StubWhisperFinalizer);
    /// false = 来自真 whisper 重解码(集成票接入后)或空音频短路。
    public let degraded: Bool

    public init(text: String, degraded: Bool) {
        self.text = text
        self.degraded = degraded
    }
}

/// 终稿段协议:对整段 PCM 全量重解码(spec §4.4;真实现 = whisper.cpp large-v3-turbo)。
/// 依赖接入(官方 SPM 或本地封装)由集成票统一改 Package.swift;本票只落协议与桩。
/// `realtimeTail` 供降级路径与终稿对照。
public protocol WhisperFinalizer: Sendable {
    func finalize(recording: RecordingSession, realtimeTail: String) async throws -> FinalTranscript
}

/// 降级桩(工单 I4 明确允许的路径):**不是 whisper**。
/// 返回实时段末值作为终稿,并标记 `degraded = true`,让上层(状态浮窗/日志)如实呈现降级。
/// 真 whisper.cpp 实现接入后直接替换本桩,协议与 HybridTranscriber 编排不变。
public struct StubWhisperFinalizer: WhisperFinalizer {
    public init() {}

    public func finalize(recording: RecordingSession, realtimeTail: String) async throws -> FinalTranscript {
        FinalTranscript(text: realtimeTail, degraded: true)
    }
}

/// 闭包式 finalizer:单测与组装注入用(闭包只收原始值,调用方无需依赖 AudioIn 模块)。
public struct ClosureWhisperFinalizer: WhisperFinalizer {
    public typealias Body = @Sendable (_ samples: [Float], _ sampleRate: Double, _ realtimeTail: String) async throws -> FinalTranscript

    private let body: Body

    public init(_ body: @escaping Body) {
        self.body = body
    }

    public func finalize(recording: RecordingSession, realtimeTail: String) async throws -> FinalTranscript {
        try await body(recording.samples, recording.sampleRate, realtimeTail)
    }
}

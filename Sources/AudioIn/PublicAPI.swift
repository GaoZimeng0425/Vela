import Foundation

/// AudioIn — 录音管道。spec §4.3;ADR-0005。
/// 真实现见工单 I3(AVAudioEngine 单会话,16k/Float32 单声道)。
public struct RecordingSession: Sendable {
    /// 16kHz 单声道 Float32 采样;空段 = 按住时长为零
    public let samples: [Float]
    public let sampleRate: Double
    public var duration: TimeInterval { sampleRate > 0 ? Double(samples.count) / sampleRate : 0 }

    public init(samples: [Float], sampleRate: Double = 16_000) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

public protocol AudioSourcing: Sendable {
    func start() async throws
    func stop() async -> RecordingSession
}

/// 占位实现(I0);I3 替换。
public struct NoopAudioSource: AudioSourcing {
    public init() {}
    public func start() async throws {}
    public func stop() async -> RecordingSession { RecordingSession(samples: []) }
}

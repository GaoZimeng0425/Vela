import Foundation

/// AudioIn — 录音管道。spec §4.3;ADR-0005。
/// 真实现见 AudioEngineSource(AVAudioEngine 单会话,16k/Float32/单声道)。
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
    /// 输入不可用/被抢占事件(macOS 经 AVAudioEngine.configurationChangeNotification 转发)。
    /// 单消费者流;默认实现立即结束(无事件源)。
    var interruptions: AsyncStream<Void> { get }
}

extension AudioSourcing {
    public var interruptions: AsyncStream<Void> { AsyncStream { $0.finish() } }
}

/// start() 失败的结构化原因。I3 要求:未授权不得静默——带用户指引文案。
public enum AudioSourceError: Error, Sendable, CustomStringConvertible, Equatable {
    /// 麦克风权限未授予(拒绝或未决定)
    case microphonePermissionDenied
    /// 无可用输入设备(头无麦克风 / 输入格式非法)
    case noInputDevice
    /// 引擎启动或 tap 安装失败;underlying 为底层错误描述
    case engineStartFailed(underlying: String)

    public var description: String {
        switch self {
        case .microphonePermissionDenied:
            "麦克风权限未授予。请打开 系统设置 > 隐私与安全性 > 麦克风,"
                + "为 VoiceOS(或启动它的终端/宿主 App)开启权限后再按住说话。"
        case .noInputDevice:
            "未检测到可用音频输入设备。请连接麦克风后在 系统设置 > 声音 > 输入 中选择输入源。"
        case .engineStartFailed(let underlying):
            "录音引擎启动失败:\(underlying)"
        }
    }
}

/// 占位实现(I0);真实管道见 AudioEngineSource。
public struct NoopAudioSource: AudioSourcing {
    public init() {}
    public func start() async throws {}
    public func stop() async -> RecordingSession { RecordingSession(samples: []) }
}

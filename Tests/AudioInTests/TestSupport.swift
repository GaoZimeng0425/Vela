import AVFoundation
import Foundation
@testable import AudioIn

// MARK: - 假引擎(注入预生成 PCM 回调;I3 验收要求)

/// 引擎接缝的测试替身:记录安装/移除/启停计数,
/// `deliver` 在调用线程同步模拟 tap 回调,确定性、不碰硬件。
final class MockTapEngine: AudioSourceEngine, @unchecked Sendable {
    let tapFormat: AVAudioFormat
    private let lock = NSLock()
    private var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var running = false
    private(set) var installCount = 0
    private(set) var removeCount = 0
    private(set) var startCount = 0

    init(tapFormat: AVAudioFormat) {
        self.tapFormat = tapFormat
    }

    func installTap(bufferSize: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        installCount += 1
        self.handler = handler
    }

    func removeTap() {
        lock.lock(); defer { lock.unlock() }
        removeCount += 1
        handler = nil
    }

    func startRunning() throws {
        lock.lock(); defer { lock.unlock() }
        startCount += 1
        running = true
    }

    func stopRunning() {
        lock.lock(); defer { lock.unlock() }
        running = false
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// 模拟 tap 回调送达一个 buffer(移除 tap 后静默丢弃)
    func deliver(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?(buffer)
    }
}

// MARK: - 合成格式与 PCM 助手

enum TestFormats {
    /// 目标格式本身:16k/Float32/单声道 → 验证直通路径的精确性
    static var mono16k: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    }

    /// 常见 Mac 内建麦克风形态:48k/Float32/立体声 → 验证降采样 + 降混
    static var stereo48k: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    }

    /// 「无输入设备」形态:0 Hz / 0 声道(拔麦后 inputFormat 的典型输出)。
    /// commonFormat 构造器拒绝 0/0,须走原始 AudioStreamBasicDescription。
    static var degenerate: AVAudioFormat {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = 0
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        asbd.mBytesPerPacket = 4
        asbd.mFramesPerPacket = 1
        asbd.mBytesPerFrame = 4
        asbd.mChannelsPerFrame = 0
        asbd.mBitsPerChannel = 32
        return AVAudioFormat(streamDescription: &asbd)!
    }
}

/// 全通道恒定幅值 buffer:重采样后应保持幅值(只验值域与帧数,避开滤波瞬态)
func makeConstantBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, amplitude: Float) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if let channels = buffer.floatChannelData {
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                channels[channel][frame] = amplitude
            }
        }
    }
    return buffer
}

/// 单声道斜坡 buffer(幅值 = base + 0.001 * i):验证拼接顺序与逐样完整性
func makeRampBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, base: Float) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if let channels = buffer.floatChannelData {
        for frame in 0..<Int(frames) {
            channels[0][frame] = base + Float(frame) * 0.001
        }
        for channel in 1..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                channels[channel][frame] = channels[0][frame]
            }
        }
    }
    return buffer
}

/// 单声道 buffer 的 Float 采样快照
func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
    Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

/// 构造注入指定权限状态的 AudioEngineSource
/// (notificationCenter 可注入私有中心:swift-testing 并行跑测试,
///  共享 .default 时兄弟用例发的事件会串进本用例的中断流)
func makeSource(
    format: AVAudioFormat,
    authorizationStatus: @escaping @Sendable () -> AVAuthorizationStatus = { .authorized },
    notificationCenter: NotificationCenter = .default
) -> (source: AudioEngineSource, engine: MockTapEngine) {
    let engine = MockTapEngine(tapFormat: format)
    let source = AudioEngineSource(
        engine: engine,
        authorizationStatus: authorizationStatus,
        notificationCenter: notificationCenter
    )
    return (source, engine)
}

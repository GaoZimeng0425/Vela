import AVFoundation
import Foundation

/// 引擎接缝(I3 分层):隔离「安装 tap + 启停引擎」。
/// 真实现 SystemAudioEngine 是 AVAudioEngine 的薄包裹,不单测;
/// 测试注入 MockTapEngine(预生成 PCM 回调)驱动整个管道。
protocol AudioSourceEngine: Sendable {
    /// tap 回调实际交付的硬件输入格式
    var tapFormat: AVAudioFormat { get }
    /// 幂等:重复安装不重复叠加 tap
    func installTap(bufferSize: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    /// 幂等:未安装时移除是 no-op
    func removeTap()
    func startRunning() throws
    func stopRunning()
    var isRunning: Bool { get }
}

/// 真引擎:AVAudioEngine inputNode 单 tap 单会话(spec §4.3)。
/// macOS 无 AVAudioSession(整类 API_UNAVAILABLE(macos)):
/// 输入被抢占/设备变更经 AVAudioEngine.configurationChangeNotification 处理,
/// 由 AudioEngineSource 订阅并转发,引擎层不感知。
final class SystemAudioEngine: AudioSourceEngine, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var tapInstalled = false

    init() {}

    var tapFormat: AVAudioFormat { engine.inputNode.inputFormat(forBus: 0) }

    func installTap(bufferSize: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !tapInstalled else { return }
        // inputNode 的 tap 必须用节点自身输入格式安装(硬件格式);换算交给 FormatConverter
        let format = engine.inputNode.inputFormat(forBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            handler(buffer)
        }
        tapInstalled = true
    }

    func removeTap() {
        lock.lock(); defer { lock.unlock() }
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    func startRunning() throws {
        lock.lock(); defer { lock.unlock() }
        guard !engine.isRunning else { return }
        try engine.start()
    }

    func stopRunning() {
        lock.lock(); defer { lock.unlock() }
        engine.stop()
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return engine.isRunning
    }
}

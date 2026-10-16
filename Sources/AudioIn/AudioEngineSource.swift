import AVFoundation
import Foundation

/// AVAudioEngine 录音源(I3)。单会话:inputNode 一个 tap,
/// 回调线程换算成 16k/Float32/单声道后拼接,stop() 返回整段 RecordingSession。
///
/// 语义(与 AudioSourcing 契约一致):
/// - start() 幂等:重复 start 不抛错、不重复安装 tap、不重置已累积数据;
/// - stop() 未 start 时返回空段不抛错;
/// - 会话可重入:stop 后再 start 从空段重新累积。
///
/// 线程模型:tap 回调在引擎内部线程;采样收集用锁保护(仓内 spike 模式:
/// final class + NSLock + @unchecked Sendable)。async 方法是同步实现的薄壳
/// (NSLock.lock/unlock 在 async 上下文不可用,锁只出现在同步函数里);
/// 换算在回调线程同步完成,跨线程传递的只有 [Float] 与 continuation(Sendable)。
///
/// 中断:macOS 上 AVAudioSession 整类不可用,输入被抢占/设备变更由
/// `NSNotification.Name.AVAudioEngineConfigurationChange`(即 SDK 头中的
/// AVAudioEngineConfigurationChangeNotification)承担,转发到 interruptions 流;
/// 只转发不自动停(会话层决定),不崩(I3 要求)。
public final class AudioEngineSource: AudioSourcing, @unchecked Sendable {
    private enum State { case idle, recording }

    public let interruptions: AsyncStream<Void>
    private let interruptionContinuation: AsyncStream<Void>.Continuation
    private let observerToken: (any NSObjectProtocol)?

    private let engine: any AudioSourceEngine
    private let authorizationStatus: @Sendable () -> AVAuthorizationStatus
    private let notificationCenter: NotificationCenter

    private let lock = NSLock()
    private var state: State = .idle
    private var assembler = PCMAssembler()

    /// 真构造:系统引擎 + AVCaptureDevice 麦克风权限检查 + 默认通知中心
    public convenience init() {
        self.init(
            engine: SystemAudioEngine(),
            authorizationStatus: { AVCaptureDevice.authorizationStatus(for: .audio) }
        )
    }

    /// 可测构造:注入假引擎/权限状态/通知中心(单测不碰硬件与真实权限)
    init(
        engine: any AudioSourceEngine,
        authorizationStatus: @escaping @Sendable () -> AVAuthorizationStatus = { .authorized },
        notificationCenter: NotificationCenter = .default
    ) {
        self.engine = engine
        self.authorizationStatus = authorizationStatus
        self.notificationCenter = notificationCenter
        (interruptions, interruptionContinuation) = AsyncStream.makeStream(of: Void.self)

        // queue: nil → 回调在发通知的线程同步执行;yield 先入缓冲,消费者晚到也能取到
        observerToken = notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [continuation = interruptionContinuation] _ in
            continuation.yield(())
        }
    }

    deinit {
        if let observerToken { notificationCenter.removeObserver(observerToken) }
        interruptionContinuation.finish()
    }

    public func start() async throws {
        try startRecording()
    }

    public func stop() async -> RecordingSession {
        stopRecording()
    }

    // MARK: - 同步实现(async 壳见上;锁不进 async 上下文)

    private func startRecording() throws {
        lock.lock(); defer { lock.unlock() }

        // 幂等:录制中重复 start 是 no-op
        guard case .idle = state else { return }

        // 权限先行:未授权必须结构化抛错带指引,不静默(I3)
        guard authorizationStatus() == .authorized else {
            throw AudioSourceError.microphonePermissionDenied
        }

        guard let converter = FormatConverter(inputFormat: engine.tapFormat) else {
            throw AudioSourceError.noInputDevice
        }

        // 复位必须在安装 tap 之前:引擎启动瞬间送达的首个回调不得被清掉
        assembler = PCMAssembler()

        // tap 回调线程:换算(同步、converter 随回调串行复用)→ 锁内拼接
        do {
            try engine.installTap(bufferSize: 4096) { [weak self] buffer in
                guard let self else { return }
                self.appendConverted(buffer, converter: converter)
            }
        } catch {
            throw AudioSourceError.engineStartFailed(underlying: String(describing: error))
        }
        do {
            try engine.startRunning()
        } catch {
            engine.removeTap()
            throw AudioSourceError.engineStartFailed(underlying: String(describing: error))
        }

        state = .recording
    }

    private func stopRecording() -> RecordingSession {
        lock.lock(); defer { lock.unlock() }

        // 空 press / 未 start 就 stop:空段不抛错
        guard case .recording = state else { return RecordingSession(samples: []) }

        engine.removeTap()
        engine.stopRunning()
        state = .idle
        return RecordingSession(samples: assembler.takeAll(), sampleRate: AudioTarget.sampleRate)
    }

    /// tap 回调入口:换算在锁外(避免持锁跑重采样),拼接在锁内
    private func appendConverted(_ buffer: AVAudioPCMBuffer, converter: FormatConverter) {
        let samples = converter.convert(buffer)
        lock.lock(); defer { lock.unlock() }
        assembler.append(samples)
    }
}

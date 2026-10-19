import AVFoundation
import Foundation

/// TTS 播报(spec §4.14;原生 AVSpeechSynthesizer 适配器)。
/// 会话播报用:决策文案念出来,面板同时显字。
@MainActor
public protocol SpeechSynthesizing: Sendable {
    /// 念完一句(取消上一句;完成、被 stop 或所在任务被取消都返回)。
    func speak(_ text: String) async
    /// 立即闭嘴(会话打断)。
    func stop()
}

/// AVSpeechSynthesizer 适配器。念中文(系统自动回落中文音色);
/// rate 略快于默认,播报不拖节奏。
///
/// 并发安全(评审 F1):delegate 只 fire 一次(幂等),且只认**自己那次**
/// utterance 的完成/取消——stop→speak 交叉时,旧 utterance 的迟到 didCancel
/// 不会 resume 新 continuation,更不会 double-resume。
@MainActor
public final class AVSpeechSynthesizerAdapter: SpeechSynthesizing {
    private let synthesizer = AVSpeechSynthesizer()
    private let rate: Float
    private let volume: Float
    /// 强持有当前 delegate(AVSpeechSynthesizer 只弱引用)
    private var activeDelegate: CompletionDelegate?

    public init(rate: Float = 0.52, volume: Float = 0.9) {
        self.rate = rate
        self.volume = volume
    }

    public func speak(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return }
        stop()
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = rate
        utterance.volume = volume
        // 任务取消(热键打断/新会话抢占)= 立即闭嘴;stop 触发 didCancel → continuation 恰好 resume 一次
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let delegate = CompletionDelegate(utterance: utterance) { [weak self] in
                    Task { @MainActor in
                        self?.activeDelegate = nil
                        self?.synthesizer.delegate = nil
                    }
                }
                delegate.onFinished = { continuation.resume() }
                activeDelegate = delegate
                synthesizer.delegate = delegate
                synthesizer.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

/// 一次性 delegate:fire 恰好一次;只认自己那次 utterance 的完成/取消。
private final class CompletionDelegate: NSObject, AVSpeechSynthesizerDelegate {
    private let ownedUtterance: AVSpeechUtterance
    /// utterance 结束后的清理(synthesizer.delegate 置 nil 等)
    private let cleanup: @Sendable () -> Void
    /// resume continuation(构造后由 owner 注入;两次 speak 交叉时旧 delegate 可能从未被注入)
    var onFinished: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var fired = false

    init(utterance: AVSpeechUtterance, cleanup: @escaping @Sendable () -> Void) {
        self.ownedUtterance = utterance
        self.cleanup = cleanup
    }

    private func finishOnce() {
        let already = lock.withLock {
            if fired { return true }
            fired = true
            return false
        }
        guard !already else { return }
        cleanup()
        onFinished?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard utterance === ownedUtterance else { return }
        finishOnce()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard utterance === ownedUtterance else { return }
        finishOnce()
    }
}

/// 闭嘴实现(测试/关闭播报用)。
public struct NoopSpeechSynthesizer: SpeechSynthesizing {
    public init() {}
    public func speak(_ text: String) async {}
    public func stop() {}
}

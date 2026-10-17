import AVFoundation
import Foundation

/// TTS 播报(spec §4.14;原生 AVSpeechSynthesizer 适配器)。
/// 会话播报用:决策文案念出来,面板同时显字。
@MainActor
public protocol SpeechSynthesizing: Sendable {
    /// 念完一句(取消上一句;完成或被取消都返回)。
    func speak(_ text: String) async
    /// 立即闭嘴(会话打断)。
    func stop()
}

/// AVSpeechSynthesizer 适配器。念中文(系统自动回落中文音色);
/// rate 略快于默认,播报不拖节奏。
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
        guard !trimmed.isEmpty else { return }
        stop()
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = rate
        utterance.volume = volume
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let delegate = CompletionDelegate { continuation.resume() }
            activeDelegate = delegate
            synthesizer.delegate = delegate
            synthesizer.speak(utterance)
        }
    }

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

/// 说完/失败/取消都算「结束」的一次性 delegate(@Sendable 回调只 resume 一次)。
private final class CompletionDelegate: NSObject, AVSpeechSynthesizerDelegate {
    private let onDone: @Sendable () -> Void

    init(onDone: @escaping @Sendable () -> Void) {
        self.onDone = onDone
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onDone()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onDone()
    }
}

/// 闭嘴实现(测试/关闭播报用)。
public struct NoopSpeechSynthesizer: SpeechSynthesizing {
    public init() {}
    public func speak(_ text: String) async {}
    public func stop() {}
}

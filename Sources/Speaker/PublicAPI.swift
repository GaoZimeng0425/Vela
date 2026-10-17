import AppKit
import Foundation

/// Speaker — 声音输出。M1 子集:听写反馈音(TTS 语音播报 M2 再加,同一模块)。
public protocol FeedbackSounding: Sendable {
    /// 进入听写(按下热键)
    func playStart()
    /// 终稿落定(松手注入成功)
    func playSuccess()
    /// 出错(启动失败/终稿失败/注入失败)
    func playError()
}

/// 系统音实现。每次播放新建 NSSound 实例(无可变共享态 → 天然 Sendable);
/// 音量偏低,反馈不吵人。
public struct NSSoundFeedback: FeedbackSounding {
    public var volume: Double

    public init(volume: Double = 0.35) {
        self.volume = volume
    }

    public func playStart() { play("Pop") }
    public func playSuccess() { play("Glass") }
    public func playError() { play("Basso") }

    private func play(_ name: String) {
        guard UserDefaults.standard.object(forKey: Self.enabledKey) == nil
            || UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        guard let sound = NSSound(named: NSSound.Name(name)) else { return }
        sound.volume = Float(volume)
        sound.play()
    }

    /// 菜单开关持久化键(默认开)
    public static let enabledKey = "voiceos.soundFeedbackEnabled"
}

/// 占位实现(测试/未接线)。
public struct NoopSoundFeedback: FeedbackSounding {
    public init() {}
    public func playStart() {}
    public func playSuccess() {}
    public func playError() {}
}

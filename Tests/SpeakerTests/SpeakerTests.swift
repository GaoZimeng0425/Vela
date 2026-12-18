import Foundation
import Testing
import Speaker

/// NSSound 播放本身不可单测(音频会话);这里验证协议语义与开关键稳定性
@Suite(.timeLimit(.minutes(1))) struct SpeakerTests {
    @Test func noopFeedbackDoesNothing() {
        let sound = NoopSoundFeedback()
        sound.playStart(); sound.playSuccess(); sound.playError()  // 不崩即过
    }

    @Test func enabledKeyStable() {
        // 开关键被 AppStorage 与 NSSoundFeedback 共用,改名会丢用户设置——锁定
        #expect(NSSoundFeedback.enabledKey == "vela.soundFeedbackEnabled")
    }
}

import Session
import StatusSurface
import SwiftUI

/// 审批卡卡头上的语音按钮(输入卡片里的是组合按钮,见 ComposerVoiceSendButton):一粒圆钮——
/// 空闲是麦克风,录音中是停止(在录由卡片底上的光表示,DESIGN.md「录音时的光」),识别中转圈
struct VoiceInputButton<V: VoiceInputSource>: View {
    @ObservedObject var voice: V

    var body: some View {
        Button(action: voice.toggle) {
            content
                .frame(width: ChatStyle.controlHeight, height: ChatStyle.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(CapsuleButtonStyle(fill: background))
        .disabled(voice.phase == .transcribing)
        .stateChangeAnimation(value: voice.phase)
        .help(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder
    private var content: some View {
        switch voice.phase {
        case .idle:
            Image(systemName: "mic.fill")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
        case .recording:
            Image(systemName: "stop.fill")
                .font(DesignTokens.Typography.iconSm)
                .foregroundStyle(SurfaceColors.text)
                .transition(.opacity)
        case .transcribing:
            TranscribingGlyph().transition(.opacity)
        }
    }

    private var background: Color {
        switch voice.phase {
        case .idle: SurfaceColors.fillHover
        case .recording, .transcribing: SurfaceColors.fillActive
        }
    }

    private var help: String {
        switch voice.phase {
        case .idle: "语音输入"
        case .recording: "停止录音并识别"
        case .transcribing: "识别中…"
        }
    }
}

/// 识别中的转圈
struct TranscribingGlyph: View {
    // 系统开了「减少动态效果」:转圈换成静态的省略号
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Image(systemName: "ellipsis")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

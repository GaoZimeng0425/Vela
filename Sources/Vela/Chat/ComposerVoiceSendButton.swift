import Session
import StatusSurface
import SwiftUI

/// 整粒的宽:左格话筒、1pt 分隔线、右格发送。住在文件私有的枚举里:泛型类型不能有 static 存储属性
private enum ComposerSendMetrics {
    static let micWidth = ChatStyle.controlHeight
    /// 只放一个箭头,不带字:默认窗宽下给模型名留出整行的位置
    static let sendWidth: CGFloat = 40
    static let dividerWidth: CGFloat = 1
    static let width = micWidth + dividerWidth + sendWidth
}

/// 输入卡片最右那一粒组合按钮(DESIGN.md「话筒与发送的组合按钮」):左格话筒、右格发送;
/// 录音中整粒是一粒安静的停止按钮(在录由卡片底上的光表示,见 RecordingGlow),点哪儿都是停止并识别;
/// 识别中右格转圈、整粒点不了。整粒的宽在所有状态下都一样,旁边的东西不挪
struct ComposerVoiceSendButton<V: VoiceInputSource>: View {
    @ObservedObject var voice: V
    let canSend: Bool
    /// 发送那一格的悬停提示
    let sendHint: String
    let send: () -> Void

    private var isIdle: Bool { voice.phase == .idle }

    /// 录过音了:之后再换回两格,发送先不接点击
    @State private var hasBeenBusy = false

    var body: some View {
        ZStack {
            switch voice.phase {
            case .idle: cells.transition(.opacity)
            case .recording: stopButton.transition(.opacity)
            case .transcribing: transcribing.transition(.opacity)
            }
        }
        .frame(width: ComposerSendMetrics.width, height: ChatStyle.controlHeight)
        .microInteractionAnimation(value: voice.phase)
        .onChange(of: isIdle) { if !isIdle { hasBeenBusy = true } }
    }

    private var cells: some View {
        HStack(spacing: 0) {
            Button(action: voice.toggle) {
                micGlyph.frame(width: ComposerSendMetrics.micWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
            }
            .buttonStyle(SegmentButtonStyle(fill: SurfaceColors.fillHover))
            .help("语音输入")
            .accessibilityLabel("语音输入")
            Rectangle().fill(SurfaceColors.edge).frame(width: ComposerSendMetrics.dividerWidth, height: ChatStyle.controlHeight)
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(DesignTokens.Typography.iconMd)
                    .foregroundStyle(canSend ? SurfaceColors.text : SurfaceColors.disabledText)
                    .frame(width: ComposerSendMetrics.sendWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
            }
            .buttonStyle(SegmentButtonStyle(fill: canSend ? SurfaceColors.fillEmphasis : SurfaceColors.fillHover))
            .disabled(!canSend)
            .help(sendHint)
            .accessibilityLabel("发送")
            // 识别完发送刚回来时不接点击:停止那一下连点的第二下别落成发送
            .modifier(ClickGrace(id: hasBeenBusy, settled: !hasBeenBusy))
        }
        .clipShape(Capsule())
    }

    /// 录音中:正中一个停止图标,按钮自己不跳动(DESIGN.md「录音时的光」)
    private var stopButton: some View {
        Button(action: voice.toggle) {
            Image(systemName: "stop.fill")
                .font(DesignTokens.Typography.iconSm)
                .foregroundStyle(SurfaceColors.text)
                .frame(width: ComposerSendMetrics.width, height: ChatStyle.controlHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillActive))
        .help("停止录音并识别")
        .accessibilityLabel("停止录音并识别")
    }

    /// 识别中:左格仍是话筒、右格转圈
    private var transcribing: some View {
        Button(action: voice.toggle) {
            HStack(spacing: ComposerSendMetrics.dividerWidth) {
                micGlyph.frame(width: ComposerSendMetrics.micWidth)
                TranscribingGlyph().frame(width: ComposerSendMetrics.sendWidth)
            }
            .frame(width: ComposerSendMetrics.width, height: ChatStyle.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillActive))
        .disabled(true)
        .help("识别中…")
        .accessibilityLabel("识别中…")
    }

    private var micGlyph: some View {
        Image(systemName: "mic.fill")
            .font(DesignTokens.Typography.iconMd)
            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
    }
}

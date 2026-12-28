import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 输入卡片最右那一粒组合按钮(DESIGN.md「话筒与发送的组合按钮」):左格话筒、右格发送;
/// 录音中整粒换成录音色,左格是停止、右格是声波,点哪儿都是停止并识别;识别中右格转圈、点不了。
/// 整粒的宽在所有状态下都一样,旁边的东西不挪
struct ComposerVoiceSendButton: View {
    @ObservedObject var voice: ChatVoiceInput
    let meter: AudioLevelMeter
    let canSend: Bool
    /// 发送那一格的悬停提示
    let sendHint: String
    let send: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let micWidth = ChatStyle.controlHeight
    /// 只放一个箭头,不带字:默认窗宽下给模型名留出整行的位置
    static let sendWidth: CGFloat = 40
    /// 右格放得下的声纹条数
    private static let waveBars = 6
    private static let dividerWidth: CGFloat = 1
    static let width = micWidth + dividerWidth + sendWidth

    private var isIdle: Bool { voice.phase == .idle }

    /// 录过音了:之后再换回两格,发送先不接点击
    @State private var hasBeenBusy = false

    var body: some View {
        ZStack {
            if isIdle { cells.transition(.opacity) } else { busy.transition(.opacity) }
        }
        .frame(width: Self.width, height: ChatStyle.controlHeight)
        .microInteractionAnimation(value: voice.phase)
        .onChange(of: isIdle) { if !isIdle { hasBeenBusy = true } }
    }

    private var cells: some View {
        HStack(spacing: 0) {
            Button(action: voice.toggle) {
                micGlyph.frame(width: Self.micWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
            }
            .buttonStyle(SegmentButtonStyle(fill: SurfaceColors.fillHover))
            .help("语音输入")
            .accessibilityLabel("语音输入")
            Rectangle().fill(SurfaceColors.edge).frame(width: Self.dividerWidth, height: ChatStyle.controlHeight)
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(DesignTokens.Typography.iconMd)
                    .foregroundStyle(canSend ? SurfaceColors.text : SurfaceColors.disabledText)
                    .frame(width: Self.sendWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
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

    /// 录音中、识别中:整粒是一个按钮
    private var busy: some View {
        let isRecording = voice.phase == .recording
        let help = isRecording ? "停止录音并识别" : "识别中…"
        return Button(action: voice.toggle) {
            HStack(spacing: Self.dividerWidth) {
                Group {
                    if isRecording {
                        Image(systemName: "stop.fill").font(DesignTokens.Typography.iconSm).foregroundStyle(VoiceInk.onRecording)
                    } else {
                        micGlyph
                    }
                }
                .frame(width: Self.micWidth)
                Group {
                    if isRecording {
                        LiveWaveform(meter: meter, bars: Self.waveBars)
                    } else {
                        TranscribingGlyph()
                    }
                }
                .frame(width: Self.sendWidth)
            }
            .frame(width: Self.width, height: ChatStyle.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: isRecording ? SurfaceColors.recording : SurfaceColors.fillActive))
        .disabled(!isRecording)
        .help(help)
        .accessibilityLabel(help)
    }

    private var micGlyph: some View {
        Image(systemName: "mic.fill")
            .font(DesignTokens.Typography.iconMd)
            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
    }
}

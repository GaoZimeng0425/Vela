import Session
import StatusSurface
import SwiftUI

/// 整粒的宽:左格话筒、1pt 分隔线、右格发送。住在文件私有的枚举里:泛型类型不能有 static 存储属性
private enum ComposerSendMetrics {
    static let micWidth = ChatStyle.controlHeight
    /// 放得下「发送 ↵」
    static let sendWidth: CGFloat = 72
    static let dividerWidth: CGFloat = 1
    static let width = micWidth + dividerWidth + sendWidth
}

/// 主 Agent 这一轮到哪儿了:输入框空着时,发送那一格照它画
enum ComposerTurn {
    case idle
    /// 话发出去了,这一轮还没开始
    case starting
    case running
    /// 按了停止,还没收完尾
    case stopping
}

extension ChatFeed {
    var composerTurn: ComposerTurn {
        if isRunning { return isStopping ? .stopping : .running }
        return messages.contains { $0.mark == .pending || $0.mark == .unsent } ? .starting : .idle
    }
}

/// 输入卡片最右那一粒组合按钮(DESIGN.md「话筒与发送的组合按钮」):左格话筒、右格发送;
/// 录音中整粒是一粒安静的停止按钮(在录由卡片底上的光表示,见 RecordingGlow),点哪儿都是停止并识别;
/// 识别中右格转圈、整粒点不了。输入框空着而有一轮在跑时,右格换成停止,刚发出与正在停时转圈。整粒的宽在所有状态下都一样,旁边的东西不挪
struct ComposerVoiceSendButton<V: VoiceInputSource>: View {
    @ObservedObject var voice: V
    let canSend: Bool
    /// 发送那一格的悬停提示
    let sendHint: String
    /// 右格画什么:`.idle` 是发送(输入框里有东西时也给它),其余是停止或转圈
    var turn = ComposerTurn.idle
    /// 停止这一轮
    var stop: () -> Void = {}
    let send: () -> Void

    private enum Cell { case mic, stop }

    private var isIdle: Bool { voice.phase == .idle }

    @FocusState private var focus: Cell?
    /// 这次录音是键盘在话筒上按出来的:话筒换成停止时焦点跟过去,再按一下就停
    @State private var startedFromKeyboard = false

    /// 录过几次音:录完换回两格,发送先不接点击
    @State private var recordings = 0

    /// 右格换没换样子:画的东西变了,或又录完一次音(录得短时这一格没重建过,只看画什么认不出来)
    private struct SendCellLook: Equatable {
        let turn: ComposerTurn
        let recordings: Int
    }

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
        .onChange(of: isIdle) { if !isIdle { recordings += 1 } }
        .onChange(of: voice.phase) {
            if voice.phase == .recording, startedFromKeyboard { focus = .stop }
            startedFromKeyboard = false
        }
    }

    private var cells: some View {
        HStack(spacing: 0) {
            Button {
                startedFromKeyboard = focus == .mic
                voice.toggle()
            } label: {
                micGlyph.frame(width: ComposerSendMetrics.micWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
            }
            .buttonStyle(SegmentButtonStyle(fill: SurfaceColors.fillHover))
            .focused($focus, equals: .mic)
            .help("语音输入")
            .accessibilityLabel("语音输入")
            Rectangle().fill(SurfaceColors.edge).frame(width: ComposerSendMetrics.dividerWidth, height: ChatStyle.controlHeight)
            ZStack {
                switch turn {
                case .idle: sendCell.transition(.opacity)
                case .running: stopTurnCell.transition(.opacity)
                case .starting: waitingCell("正在发出…").transition(.opacity)
                case .stopping: waitingCell("正在停止…").transition(.opacity)
                }
            }
            .microInteractionAnimation(value: turn)
            // 这一格刚换了样子时不接点击:连点发送的第二下别落成停止,停止录音那一下连点的第二下别落成发送
            .modifier(ClickGrace(id: SendCellLook(turn: turn, recordings: recordings), settled: recordings == 0))
        }
        .clipShape(Capsule())
    }

    private var sendCell: some View {
        Button(action: send) {
            cellLabel("发送", icon: "return").foregroundStyle(canSend ? SurfaceColors.text : SurfaceColors.disabledText)
        }
        .buttonStyle(SegmentButtonStyle(fill: canSend ? SurfaceColors.fillEmphasis : SurfaceColors.fillHover))
        .disabled(!canSend)
        .help(sendHint)
        .accessibilityLabel("发送")
    }

    private var stopTurnCell: some View {
        Button(action: stop) {
            cellLabel("停止", icon: "stop.fill").foregroundStyle(SurfaceColors.text)
        }
        .buttonStyle(SegmentButtonStyle(fill: SurfaceColors.fillEmphasis))
        .help("停止这一轮")
        .accessibilityLabel("停止这一轮")
    }

    private func cellLabel(_ text: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Text(text).font(DesignTokens.Typography.bodyStrong)
            Image(systemName: icon).font(DesignTokens.Typography.iconXs)
        }
        .frame(width: ComposerSendMetrics.sendWidth, height: ChatStyle.controlHeight).contentShape(Rectangle())
    }

    /// 转圈,点不了
    private func waitingCell(_ hint: String) -> some View {
        TranscribingGlyph()
            .frame(width: ComposerSendMetrics.sendWidth, height: ChatStyle.controlHeight)
            .background(SurfaceColors.fillHover)
            .help(hint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(hint)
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
        .focused($focus, equals: .stop)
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
            .font(DesignTokens.Typography.iconSm)
            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
    }
}

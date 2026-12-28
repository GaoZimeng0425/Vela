import Combine
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 审批卡卡头上的语音按钮(输入卡片里的是组合按钮,见 ComposerVoiceSendButton):麦克风圆钮 → 录音时变成等高、更宽的波形胶囊 → 识别中转圈 → 回到麦克风。
struct VoiceInputButton: View {
    @ObservedObject var voice: ChatVoiceInput
    let meter: AudioLevelMeter
    // 系统开了「减少动态效果」:形变改成直接切换(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let recordingWidth: CGFloat = 84

    var body: some View {
        Button(action: voice.toggle) {
            content
                .frame(width: width, height: ChatStyle.controlHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: background))
        .disabled(voice.phase == .transcribing)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8), value: voice.phase)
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
            LiveWaveform(meter: meter)
                .padding(.horizontal, 12)
                .transition(.opacity)
        case .transcribing:
            TranscribingGlyph()
        }
    }

    private var width: CGFloat {
        voice.phase == .recording ? Self.recordingWidth : ChatStyle.controlHeight
    }

    private var background: Color {
        switch voice.phase {
        case .idle: SurfaceColors.fillHover
        case .recording: SurfaceColors.recording
        case .transcribing: SurfaceColors.fillActive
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

/// 压在录音色上的字与图标:两种外观都是白的
enum VoiceInk {
    static let onRecording = Color.white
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

/// 跟着麦克风电平滚动的竖条波形:最新电平从右侧进入。
struct LiveWaveform: View {
    let meter: AudioLevelMeter
    /// 画最近的几根
    var bars = LevelHistory.barCount
    @StateObject private var history = LevelHistory()

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(history.levels.suffix(bars).enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(VoiceInk.onRecording)
                    .frame(width: 2.5, height: 3 + CGFloat(level) * 15)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { history.start(meter) }
        .onDisappear { history.stop() }
        .accessibilityHidden(true)
    }
}

/// 定时采样电平,保留最近若干个点。
@MainActor
private final class LevelHistory: ObservableObject {
    static let barCount = 12

    @Published private(set) var levels = [Float](repeating: 0, count: LevelHistory.barCount)
    private var timer: Timer?

    func start(_ meter: AudioLevelMeter) {
        stop()
        levels = [Float](repeating: 0, count: Self.barCount)
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            let level = meter.level
            MainActor.assumeIsolated { self?.push(level) }
        }
        // common 模式:拖动窗口、打开菜单时(event-tracking)波形也不停
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func push(_ level: Float) {
        levels = Array(levels.dropFirst()) + [level]
    }
}

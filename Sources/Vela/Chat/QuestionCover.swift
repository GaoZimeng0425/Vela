import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 一张问卡(ADR-0063):主 Agent 拿不准时盖住输入卡片,让用户选或写;答完收走,模型接着做。
/// 与审批卡同一个位置、同一套规矩(卡只能按掉,挂着时来的话攒着):卡头、问的话、说明、选项行、「其他」一行、按钮。
/// 单选点一下就交;多选打勾再点「确定」;自由回答(没有选项)在输入框里写、回车交。随时可「跳过」——不算同意,模型按自己的假设往下做。
/// 问的话、选项行、输入行与按钮是与状态浮窗同一套零件(StatusSurface 的 QuestionCardParts),小一号;两处各写各的草稿,先交的那处算数(ADR-0070)
struct QuestionCover<V: VoiceInputSource>: View {
    @ObservedObject var voice: V
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float
    /// 卡挂着时还没读的用户的话(最近一句;nil = 没有):非空时出提示行
    let parked: String?

    /// 草稿跟着它走:换了一张问卡,外面换 `id` 重建
    @State private var card: QuestionCard

    init(card: QuestionCard, voice: V, voiceLevel: @escaping () -> Float = { AudioLevelMeter.microphone.level }, parked: String?) {
        _card = State(initialValue: card)
        self.voice = voice
        self.voiceLevel = voiceLevel
        self.parked = parked
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
            header.fixedSize(horizontal: false, vertical: true)
            ScrollWhenTall { QuestionCardBody(card, size: .compact) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) // 卡比内容高时空的一截落在这儿,按钮贴着卡底
            if let parked { ParkedWordsNote(text: parked) }
            QuestionCardButtons(card, size: .compact)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(ClickGrace(id: card.id))
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, ChatStyle.composerBottomInset)
        // 录音时的光(DESIGN.md「录音时的光」):卡盖着输入卡片时,由它亮
        .background {
            if voice.phase == .recording { RecordingGlow(level: voiceLevel).transition(.opacity) }
        }
        .stateChangeAnimation(value: voice.phase == .recording)
    }

    /// 卡头:「等你选」徽标 + 小标题;录音时右上一粒停止按钮(理由同审批卡)
    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            StageBadge(card.badge, tint: SurfaceColors.amberTint).fixedSize()
            if let title = card.header {
                Text(title)
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(ComposerPopup.detailColor)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if voice.phase != .idle { VoiceInputButton(voice: voice) }
        }
    }
}

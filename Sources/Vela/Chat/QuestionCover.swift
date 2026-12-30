import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 一张问卡(ADR-0063):主 Agent 拿不准时盖住输入卡片,让用户选或写;答完收走,模型接着做。
/// 与审批卡同一个位置、同一套规矩(卡只能按掉,挂着时来的话攒着):卡头、问的话、说明、选项行、「其他」一行、按钮。
/// 单选点一下就交;多选打勾再点「确定」;自由回答(没有选项)在输入框里写、回车交。随时可「跳过」——不算同意,模型按自己的假设往下做。
/// 行样式照输入卡片弹出的下拉单(ComposerPopupShell / MenuRowHighlight);只用 DesignTokens 与 SurfaceColors
struct QuestionCover<V: VoiceInputSource>: View {
    let current: QuestionCenter.Pending
    let center: QuestionCenter
    @ObservedObject var voice: V
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float = { AudioLevelMeter.microphone.level }
    /// 卡挂着时还没读的用户的话(最近一句;nil = 没有):非空时出提示行
    let parked: String?

    @State private var picked: Set<Int> = []
    @State private var custom = ""
    @State private var hovered: Int?
    @FocusState private var writing: Bool

    private var asking: QuestionCenter.Asking { current.asking }

    var body: some View {
        VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
            header.fixedSize(horizontal: false, vertical: true)
            ScrollWhenTall {
                VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
                    Text(asking.question)
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = asking.detail {
                        Text(detail)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(ComposerPopup.detailColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    options
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) // 卡比内容高时空的一截落在这儿,按钮贴着卡底
            if let parked { ParkedWordsNote(text: parked) }
            buttons
                .fixedSize(horizontal: false, vertical: true)
                .modifier(ClickGrace(id: current.requestID))
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, ChatStyle.composerBottomInset)
        // 录音时的光(DESIGN.md「录音时的光」):卡盖着输入卡片时,由它亮
        .background {
            if voice.phase == .recording { RecordingGlow(level: voiceLevel).transition(.opacity) }
        }
        .stateChangeAnimation(value: voice.phase == .recording)
        .onAppear {
            // 自由回答只有写这一条路:输入框直接拿焦点。有选项的不抢,点一下再写
            if asking.options.isEmpty { writing = true }
        }
    }

    /// 卡头:「等你选」徽标 + 小标题;录音时右上一粒停止按钮(理由同审批卡)
    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            StageBadge(asking.options.isEmpty ? "等你答" : "等你选", tint: SurfaceColors.amberTint).fixedSize()
            if let title = asking.header {
                Text(title)
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(ComposerPopup.detailColor)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if voice.phase != .idle { VoiceInputButton(voice: voice) }
        }
    }

    @ViewBuilder private var options: some View {
        if asking.options.isEmpty {
            answerField(placeholder: "写你的回答")
        } else {
            ForEach(asking.options.indices, id: \.self) { index in
                optionRow(index, asking.options[index])
            }
            answerField(placeholder: "其他…自己写一个")
        }
    }

    /// 一个选项行:单选是圆点、多选是方框;点一下单选就交、多选打勾。标签一行放不下截尾,悬停看全;推荐项带标
    private func optionRow(_ index: Int, _ option: QuestionCenter.Option) -> some View {
        let chosen = picked.contains(index)
        return Button {
            if asking.multiple {
                if chosen { picked.remove(index) } else { picked.insert(index) }
            } else {
                center.answer(requestID: current.requestID, selected: [index], custom: nil)
            }
        } label: {
            HStack(spacing: ComposerPopup.rowSpacing) {
                Image(systemName: asking.multiple ? (chosen ? "checkmark.square.fill" : "square") : (chosen ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(chosen ? AnyShapeStyle(SurfaceColors.greenOnGlass) : AnyShapeStyle(SurfaceColors.text))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(option.label).lineLimit(1).truncationMode(.tail)
                        if index == asking.recommended { Text("推荐").font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor) }
                    }
                    if let note = option.description {
                        Text(note).font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(DesignTokens.Typography.body)
            .foregroundStyle(SurfaceColors.text)
            .composerPopupRow()
            .background(MenuRowHighlight(isOn: hovered == index))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
        .help(option.label)
        .accessibilityLabel([option.label, index == asking.recommended ? "推荐" : "", option.description ?? ""].filter { !$0.isEmpty }.joined(separator: ","))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// 自己写一行:自由回答的输入框,或有选项时的「其他」。回车:单选直接交;多选留着,点「确定」一起交
    private func answerField(placeholder: String) -> some View {
        HStack(spacing: ComposerPopup.rowSpacing) {
            if !asking.options.isEmpty {
                Image(systemName: "pencil").foregroundStyle(SurfaceColors.text).accessibilityHidden(true)
            }
            TextField(placeholder, text: $custom)
                .textFieldStyle(.plain)
                .font(DesignTokens.Typography.body)
                .focused($writing)
                .onSubmit { if !asking.multiple { submit() } }
                .accessibilityLabel(placeholder)
        }
        .foregroundStyle(SurfaceColors.text)
        .composerPopupRow()
        .background(MenuRowHighlight(isOn: !custom.isEmpty))
    }

    /// 「跳过」在左,多选时右边多一粒「确定」(选了或写了才点得了)
    private var buttons: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Button("跳过") { center.skip(requestID: current.requestID) }
                .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover))
                .foregroundStyle(SurfaceColors.text)
                .help("不答这个问题,让 Vela 按它自己的判断往下做")
            Spacer(minLength: 0)
            if asking.multiple {
                Button("确定") { submit() }
                    .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.greenTint))
                    .foregroundStyle(SurfaceColors.text)
                    .disabled(picked.isEmpty && custom.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .font(DesignTokens.Typography.label)
    }

    /// 交出选了的与自己写的;什么都没有不交(单选回车时输入框空着就是没答)
    private func submit() {
        let written = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        center.answer(requestID: current.requestID, selected: picked.sorted(), custom: written.isEmpty ? nil : written)
    }
}

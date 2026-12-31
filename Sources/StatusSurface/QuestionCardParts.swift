import SwiftUI

// MARK: - 问卡的零件(状态浮窗的问卡、对话窗口里盖住输入卡片的问卡共用)

/// 问的话、说明、选项行、自己写的一行,从上到下。单选点一下就交;多选打勾再点「确定」。
/// 行样式照输入卡片弹出的下拉单(MenuRow);大小两号同放行卡(GateCardSize)
public struct QuestionCardBody: View {
    let card: QuestionCard
    let size: GateCardSize
    let writing: QuestionWriting?
    @State private var hovered: Int?

    /// writing:窗口平时不接键盘的给(状态浮窗);nil = 窗口本来就接,输入框一直是输入框
    public init(_ card: QuestionCard, size: GateCardSize, writing: QuestionWriting? = nil) {
        self.card = card
        self.size = size
        self.writing = writing
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: size.rowSpacing) {
            Text(card.question)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = card.detail {
                Text(detail)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(SurfaceColors.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(card.options.indices, id: \.self) { optionRow($0, card.options[$0]) }
            answerRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 一个选项行:单选是圆点、多选是方框。标签一行放不下截尾,悬停看全;推荐项带标
    private func optionRow(_ index: Int, _ option: QuestionCard.Option) -> some View {
        let chosen = card.draft.picked.contains(index)
        let isRecommended = index == card.recommended
        return Button { card.pick(index) } label: {
            HStack(spacing: MenuRow.spacing) {
                Image(systemName: card.multiple ? (chosen ? "checkmark.square.fill" : "square") : "circle")
                    .foregroundStyle(chosen ? AnyShapeStyle(SurfaceColors.greenOnGlass) : AnyShapeStyle(SurfaceColors.text))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(option.label).lineLimit(1).truncationMode(.tail)
                        if isRecommended { Text("推荐").font(DesignTokens.Typography.caption) }
                    }
                    if let note = option.note {
                        Text(note).font(DesignTokens.Typography.caption).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(DesignTokens.Typography.body)
            .foregroundStyle(SurfaceColors.text)
            .menuRow(isOn: hovered == index)
        }
        .buttonStyle(QuestionRowStyle())
        .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
        .help(option.label)
        .accessibilityLabel([option.label, isRecommended ? "推荐" : "", option.note ?? ""].filter { !$0.isEmpty }.joined(separator: ","))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// 自己写一行:自由回答的输入框,或有选项时的「其他」。窗口不接键盘时先是一行字,点了才换成输入框
    private var answerRow: some View {
        let placeholder = card.options.isEmpty ? "写你的回答" : "其他…自己写一个"
        return HStack(spacing: MenuRow.spacing) {
            if !card.options.isEmpty {
                Image(systemName: "pencil").accessibilityHidden(true)
            }
            if let writing, !writing.isOn {
                Button(action: writing.begin) {
                    Text(card.draft.custom.isEmpty ? placeholder : card.draft.custom)
                        .foregroundStyle(card.draft.custom.isEmpty ? SurfaceColors.secondaryText : SurfaceColors.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(QuestionRowStyle())
                .accessibilityLabel(placeholder)
            } else {
                // 自由回答只有写这一条路:直接拿焦点。有选项的不抢,点一下再写;浮窗上换成输入框就是因为点了
                AnswerField(card: card, placeholder: placeholder, focusesAtOnce: card.options.isEmpty || writing != nil, onExit: writing?.end)
            }
        }
        .font(DesignTokens.Typography.body)
        .foregroundStyle(SurfaceColors.text)
        .menuRow(isOn: writing?.isOn == true || !card.draft.custom.isEmpty)
    }
}

/// 窗口平时不接键盘时,那一行怎么开始写、怎么不写了
public struct QuestionWriting {
    let isOn: Bool
    let begin: @MainActor () -> Void
    let end: @MainActor () -> Void
}

/// 回车:单选直接交;多选留着,点「确定」一起交。Esc 只离开这一行,不算跳过
private struct AnswerField: View {
    @Bindable var draft: QuestionDraft
    let card: QuestionCard
    let placeholder: String
    let focusesAtOnce: Bool
    let onExit: (@MainActor () -> Void)?
    @FocusState private var isFocused: Bool

    init(card: QuestionCard, placeholder: String, focusesAtOnce: Bool, onExit: (@MainActor () -> Void)?) {
        self.card = card
        draft = card.draft
        self.placeholder = placeholder
        self.focusesAtOnce = focusesAtOnce
        self.onExit = onExit
    }

    var body: some View {
        TextField(placeholder, text: $draft.custom)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onSubmit { if !card.multiple { card.submit() } }
            .onExitCommand(perform: onExit)
            .onAppear { if focusesAtOnce { isFocused = true } }
            .accessibilityLabel(placeholder)
    }
}

/// 「跳过」占满一行;多选时右边多一个「确定」(选了或写了才点得了),两个等宽
public struct QuestionCardButtons: View {
    let card: QuestionCard
    let size: GateCardSize

    public init(_ card: QuestionCard, size: GateCardSize) {
        self.card = card
        self.size = size
    }

    public var body: some View {
        FullWidthRow {
            Button("跳过") { card.skip() }
                .buttonStyle(GateBlockButton(fill: SurfaceColors.fillHover, size: size))
                .help("不答这个问题,让 Vela 按它自己的判断往下做")
            if card.multiple {
                Button("确定") { card.submit() }
                    .buttonStyle(GateBlockButton(fill: SurfaceColors.greenTint, size: size))
                    .disabled(!card.canSubmit)
            }
        }
    }
}

/// 整行可点、没有自己的底(底由行画);点不了时不变淡:刚换上来那一小段不闪
private struct QuestionRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? ControlState.pressedOpacity : 1)
    }
}

// MARK: - 状态浮窗上的问卡

/// 与放行卡同一张玻璃、同一套留白:徽标与小标题、问卡的零件、一排按钮。键盘只在点了输入行之后才接
struct FloatingQuestion: View {
    let card: QuestionCard
    let writing: QuestionWriting
    let grip: PanelGrip

    /// 卡内宽:定住,选项长短不一时卡不跟着变
    private static let width: CGFloat = 400
    /// 问的话与选项最多多高,再多在里面滚,按钮总看得见
    private static let bodyMaxHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: GateCardSize.regular.rowSpacing) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                WaitingBadge(title: card.badge, symbol: "questionmark.bubble.fill")
                if let header = card.header {
                    Text(header).font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.text).lineLimit(1)
                }
                Spacer(minLength: 0)
                grip
            }
            HeightLimit(limit: Self.bodyMaxHeight) {
                ScrollWhenTall { QuestionCardBody(card, size: .regular, writing: writing) }
            }
            QuestionCardButtons(card, size: .regular)
        }
        .frame(idealWidth: Self.width, maxWidth: .infinity, alignment: .leading)
        .modifier(ClickGrace(id: card.id)) // 单选点一下就交:刚冒出来时别接住本来要点别处的那一下
    }
}

/// 浮窗上「在等你」的徽标:琥珀色的图标与淡底,主色的字(待放行、等你选、等你答)
struct WaitingBadge: View {
    let title: String
    let symbol: String

    var body: some View {
        Label {
            Text(title).foregroundStyle(SurfaceColors.text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(SurfaceColors.amber)
        }
        .font(DesignTokens.Typography.label)
        .frame(height: 15) // 定高,理由同按钮
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(SurfaceColors.amberTint))
    }
}

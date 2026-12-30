import AgentCore
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 席位上盖着输入卡片的那张卡(ADR-0063「席位泛化」):有审批在等的是审批卡,主 Agent 拿不准问用户的是问卡。
/// 同一时刻只有一张:先审批后问卡。卡只能按掉、挂着时来的话攒着,两张卡同一条规矩(ADR-0060)
enum CoveringCard {
    case approval(TaskCardApprover.Pending)
    case question(QuestionCenter.Pending)

    /// 请求编号:换了一张就是一张新卡(滚动位置、「先不接点击」都从头来)
    var requestID: String {
        switch self {
        case .approval(let card): card.requestID
        case .question(let card): card.requestID
        }
    }

    /// 读屏叫它什么
    var label: String {
        switch self {
        case .approval: "审批卡"
        case .question: "问卡"
        }
    }
}

/// 盖住输入卡片的那张卡挂到对话窗口内容上的全部接线(ADR-0021 第 13 条、ADR-0063):席位上有卡时盖住输入卡片,答完收走。
/// 位置复用输入卡片报上来的那一份(ComposerCardAnchorKey),同两种下拉单;它盖在下拉单之上。
/// ChatView 只留一处 `.modifier(ComposerCoverHookup(...))`,另把输入卡片自己藏起来、给列表末尾留出卡高出来的那一截(见 ChatView.inputCard、coverOverhang)
struct ComposerCoverHookup<V: VoiceInputSource>: ViewModifier {
    let approvals: TaskCardApprover?
    let questions: QuestionCenter?
    /// 各件任务的卡:审批卡上写清是哪一件在问
    let tasks: [String: ChatFeed.TaskEntry]
    /// 正在录音时来了卡,录音那粒停止按钮跟着输入卡片隐去了:卡上接着出一粒
    let voice: V
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float = { AudioLevelMeter.microphone.level }
    /// 卡挂着时还没读的用户的话(最近一句;nil = 没有):卡上写一行「等这张卡答了再读」。
    /// 做成闭包是为了只在卡真的挂着时才算(ADR-0060:卡只能按掉)
    let parkedWords: () -> String?
    /// 卡比输入卡片高出多少,收走就是 0:列表末尾照它留空
    @Binding var overhang: CGFloat
    /// 卡来了:从输入卡片弹出的下拉单先收起
    let closePopups: () -> Void

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(ComposerCardAnchorKey.self) { card in
            WaitingCover(approvals: approvals, questions: questions) { covering in
                if let card, let covering {
                    ComposerCoverLayer(card: card, label: covering.label, overhang: $overhang) { cover(covering) }
                        .onAppear(perform: closePopups)
                        .onDisappear { overhang = 0 }
                }
            }
        }
    }

    @ViewBuilder private func cover(_ covering: CoveringCard) -> some View {
        switch covering {
        case .approval(let current):
            if let approvals {
                ApprovalCover(current: current, othersWaiting: approvals.waitingCount - 1, asker: asker(of: current),
                              voice: voice, voiceLevel: voiceLevel, parked: parkedWords(), approvals: approvals)
                    .id(current.requestID)
            }
        case .question(let current):
            if let questions {
                QuestionCover(current: current, center: questions, voice: voice, voiceLevel: voiceLevel, parked: parkedWords())
                    .id(current.requestID)
            }
        }
    }

    /// 是谁在问:任务说明;主 Agent 自己调工具要放行的写「主 Agent」;看板上没有这件的写任务号(同任务卡)
    private func asker(of pending: TaskCardApprover.Pending) -> String {
        pending.taskID == AgentProfile.mainID ? "主 Agent" : tasks[pending.taskID]?.instruction ?? pending.taskID
    }
}

/// 观察放行中心与问人中心,把席位上那张卡交给内容:有审批先给审批卡,没有再看问卡;两个都没接就是没有卡。
/// 装配(接了哪几个中心)定了之后 `content` 只在一处被调——卡来、卡走都是同一处换参数,底下的输入卡片是同一张:
/// 不然分支一切换它就被重建,「刚揭开不接点击」的计时、光标与焦点的记忆、正在组字的草稿都丢了
struct WaitingCover<Content: View>: View {
    let approvals: TaskCardApprover?
    let questions: QuestionCenter?
    @ViewBuilder let content: (CoveringCard?) -> Content

    var body: some View {
        switch (approvals, questions) {
        case let (approvals?, questions?): Watching(approvals: approvals, questions: questions, content: content)
        case let (approvals?, nil): OnlyApprovals(approvals: approvals, content: content)
        case let (nil, questions?): OnlyQuestions(questions: questions, content: content)
        case (nil, nil): content(nil)
        }
    }

    private struct Watching: View {
        @ObservedObject var approvals: TaskCardApprover
        @ObservedObject var questions: QuestionCenter
        let content: (CoveringCard?) -> Content

        var body: some View {
            content(approvals.pending.first.map(CoveringCard.approval) ?? questions.pending.map(CoveringCard.question))
        }
    }

    private struct OnlyApprovals: View {
        @ObservedObject var approvals: TaskCardApprover
        let content: (CoveringCard?) -> Content

        var body: some View { content(approvals.pending.first.map(CoveringCard.approval)) }
    }

    private struct OnlyQuestions: View {
        @ObservedObject var questions: QuestionCenter
        let content: (CoveringCard?) -> Content

        var body: some View { content(questions.pending.map(CoveringCard.question)) }
    }
}

/// 卡摆在哪:左右边、底边与输入卡片对齐,至少和它一样高,内容多就往上长;离窗口顶边留的空同下拉单(ComposerPopup.room)
private struct ComposerCoverLayer<Cover: View>: View {
    let card: Anchor<CGRect>
    let label: String
    @Binding var overhang: CGFloat
    @ViewBuilder let cover: Cover

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy[card]
            cover
                .frame(minHeight: frame.height, maxHeight: max(frame.height, frame.maxY - ChatStyle.composerMargin))
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height - frame.height } action: { overhang = max(0, $0) }
                .modifier(RaisedGlassCard())
                .contentShape(RaisedGlassCard.shape) // 整张卡接住点击:空白处点下去不落到底下的消息上
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
                .frame(width: frame.width)
                .padding(.leading, frame.minX)
                .padding(.bottom, proxy.size.height - frame.maxY)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }
}

/// 一张审批卡:谁在问、还有几件在等,往下是与状态浮窗、任务面板同一套零件(GateCardParts,小一号)。
/// 卡高到顶时只有命令块缩短、在块里滚(见 GateReasonText);谁在问、范围说明与按钮总看得全
private struct ApprovalCover<V: VoiceInputSource>: View {
    let current: TaskCardApprover.Pending
    let othersWaiting: Int
    let asker: String
    @ObservedObject var voice: V
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float = { AudioLevelMeter.microphone.level }
    /// 卡挂着时还没读的用户的话(最近一句;nil = 没有):非空时出提示行
    let parked: String?
    let approvals: TaskCardApprover

    var body: some View {
        VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
            header.fixedSize(horizontal: false, vertical: true)
            GateReasonText(GateReason(current.reason), size: .compact)
                // 卡比内容高时(输入卡片里草稿有好几行)空的一截落在这儿,按钮照旧贴着卡底
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            GateScopeText(always: current.alwaysScope)
            if let parked { ParkedWordsNote(text: parked) }
            ApprovalButtons(pending: current, approvals: approvals)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(ClickGrace(id: current.requestID))
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, ChatStyle.composerBottomInset)
        // 录音时的光(DESIGN.md「录音时的光」):审批卡盖着输入卡片时,由它亮
        .background {
            if voice.phase == .recording { RecordingGlow(level: voiceLevel).transition(.opacity) }
        }
        .stateChangeAnimation(value: voice.phase == .recording)
    }

    /// 比问的话小一号、同为一级色:主次靠字号分(见 ComposerPopup.detailColor)
    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            StageBadge(stage: .awaitingApproval).fixedSize()
            Text(asker)
                .font(DesignTokens.Typography.label)
                .foregroundStyle(ComposerPopup.detailColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if othersWaiting > 0 {
                Text("还有 \(othersWaiting) 件在等")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(ComposerPopup.detailColor)
                    .fixedSize()
            }
            // 放卡头不放按钮那一排:最窄的窗口里那一排放不下它;录完撤掉时卡从上面变矮,按钮不挪位
            if voice.phase != .idle { VoiceInputButton(voice: voice) }
        }
    }
}

/// 卡挂着时用户又说了话的那行提示(ADR-0060:卡只能按掉,话攒着等卡答完再读):写明他说的没被丢掉,
/// 只是还没轮到。同一套灰与字号照卡头「还有 N 件在等」;一行放不下截尾,悬停看全说的是什么。审批卡与问卡共用
struct ParkedWordsNote: View {
    let text: String

    var body: some View {
        Text("你说的「\(text)」等这张卡答了再读")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(ComposerPopup.detailColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
    }
}

/// 一张审批卡的一排按钮,接到放行中心:按请求编号答(ADR-0036 第 3.5 节),编号换了的旧卡答了也不生效。
/// 不挂快捷键(见 GateButtons)。对话窗口的审批卡与任务面板的放行条共用
struct ApprovalButtons: View {
    let pending: TaskCardApprover.Pending
    let approvals: TaskCardApprover

    var body: some View {
        GateButtons(size: .compact, shortcuts: false,
                    deny: { answer(.denied) },
                    alwaysAllow: pending.alwaysScope.map { _ in { answer(.always) } },
                    approve: { answer(.allowed) })
    }

    private func answer(_ decision: Approval) {
        approvals.answer(requestID: pending.requestID, decision: decision, from: .mac)
    }
}

/// 刚换上来的控件先不接点击:上一张卡上连点的第二下、本来要点输入卡片的那一下,不会落到它上面。
/// `id` 一变就重新算
struct ClickGrace<ID: Equatable>: ViewModifier {
    let id: ID
    @State private var settled: Bool

    /// settled:一开始就接点击(没有东西刚被换下去)
    init(id: ID, settled: Bool = false) {
        self.id = id
        _settled = State(initialValue: settled)
    }

    func body(content: Content) -> some View {
        content
            .disabled(!settled)
            .onChange(of: id) { settled = false }
            .task(id: id) {
                do { try await Task.sleep(for: ApprovalCoverTiming.clickGrace) } catch { return } // 又换了一张,或收走了
                settled = true
            }
    }
}

enum ApprovalCoverTiming {
    /// 新换上来的卡(与揭开后的输入卡片)多久之后才接点击:比系统默认的双击间隔(500 毫秒)长一点
    static let clickGrace: Duration = .milliseconds(600)
}

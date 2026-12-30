import AgentCore
import Session
import StatusSurface
import SwiftUI
import TaskBoard

/// 任务卡、审批卡与问卡上的手动操作(ADR-0024 4.2 第 6、8 条、ADR-0063):放行、停止都不经事件,直接作用到那一次运行;
/// 点开某一步时按会话记录 id 读出那一步的工具结果全文。由组装根接线;没接时按钮不出现。
struct ChatTaskActions {
    /// 放行中心:看有没有在等的、替用户作决定
    let approvals: TaskCardApprover?
    /// 问人中心(ADR-0063):问卡盖住输入卡片,答卡走它
    let questions: QuestionCenter?
    /// 卡上的停止按钮
    let stop: (@MainActor (String) -> Void)?
    /// 读某次运行某一步的全文(会话记录 id、调用 id);在后台读,读不出为 nil
    let stepDetail: @Sendable (String, String) async -> TaskStepRecord?
    /// 读某一步那条回复的用量(会话 id、调用 id,ADR-0026 第 3 节);在后台读,读不出为 nil。
    /// 读法在会话核心(`AgentSessions.stepUsage`),由组装根接进来;不接就读不出
    let stepUsage: @Sendable (String, String) async -> TaskTokenUsage?
    /// 这件任务的卡露出来了:旧任务的步骤没有说明的,去会话记录里补(`TaskStepBackfill`;任务号)
    let backfill: @MainActor (String) -> Void

    /// 席位上有没有卡盖着输入卡片(审批卡或问卡):盖着时发不出消息、大图不开
    @MainActor var covered: Bool { approvals?.pending.isEmpty == false || questions?.pending != nil }

    init(approvals: TaskCardApprover?, stop: (@MainActor (String) -> Void)?,
         stepDetail: @escaping @Sendable (String, String) async -> TaskStepRecord?,
         stepUsage: @escaping @Sendable (String, String) async -> TaskTokenUsage? = { _, _ in nil },
         backfill: @escaping @MainActor (String) -> Void = { _ in }, questions: QuestionCenter? = nil) {
        self.approvals = approvals
        self.questions = questions
        self.stop = stop
        self.stepDetail = stepDetail
        self.stepUsage = stepUsage
        self.backfill = backfill
    }

    @MainActor static let inert = ChatTaskActions(approvals: nil, stop: nil, stepDetail: { _, _ in nil },
                                                  stepUsage: { _, _ in nil })
}

/// 消息列表里的一张任务卡。标题那一行(类型、一句话说明、在哪一列、谁在做)是唯一的开关;它正下方固定一行:
/// 收着时在跑写当前这一步、结束写统计,展开写统计,不是按钮。展开后是一步一行,再点某一步看它的真实命令与输出。
/// 等放行时任务面板里的卡上出放行 / 拒绝;没结束时标题那一行上就有停止。
/// 用量一行在展开区(ADR-0026 第 3 节),收起时不出(任务卡的界面说明 docs/design/task-card.md)。
/// 任务面板的浮窗不用这张卡:那里标题已经写了任务说明,见 TaskFloatingPanel
struct TaskCardRow: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let actions: ChatTaskActions
    /// 等放行时卡上出不出按钮。对话窗口的列表里不出:要答的都在盖住输入卡片的审批卡上(ApprovalCover),卡上只留徽标
    let offersApproval: Bool
    /// 点开、收起这张卡或卡里某一步的时候说一声(这一处的记号、点开没有;卡里的记号在卡的后面加「/」)。对话窗口借它让列表停住——
    /// 点开是看历史,列表要是接着跟,展开的这一片会把列表拽到底(见 ChatScrollFollow.historyOpened);任务面板的列表与分列不传
    let onExpansionChange: ((String, Bool) -> Void)?
    /// 卡上的用量一行从这里读(会话层的 `TaskEntry` 没有用量;桥转交看板的卡时另记一份)
    @ObservedObject var usageFeed: TaskUsageFeed
    /// 谁派的它、它派了谁(ADR-0044);由摆卡的一方从全部任务里现推
    let kinship: TaskKinship

    @State private var expanded = false
    /// 标题放不下、写不全:展开时多写一遍全文
    @State private var titleIsCut = false

    init(taskID: String, entry: ChatFeed.TaskEntry?, actions: ChatTaskActions, usageFeed: TaskUsageFeed = .shared,
         offersApproval: Bool = true, kinship: TaskKinship = .none, onExpansionChange: ((String, Bool) -> Void)? = nil) {
        self.kinship = kinship
        self.taskID = taskID
        self.entry = entry
        self.actions = actions
        self.usageFeed = usageFeed
        self.offersApproval = offersApproval
        self.onExpansionChange = onExpansionChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
            HStack(spacing: 6) {
                DisclosureButton {
                    let opens = !expanded
                    expanded = opens
                    onExpansionChange?(historyKey, opens)
                } label: { titleLine }
                    .accessibilityLabel(spokenSummary)
                TaskStopButton(taskID: taskID, entry: entry, stop: actions.stop, hint: kinship.stopHint)
            }
            if !expanded, kinship.waitingLine != nil {
                TaskWaitingLine(kinship: kinship)
            } else if let summary = TaskCardSummary(entry: entry, expanded: expanded) {
                TaskCardSummaryLine(summary: summary)
            }
            TaskLeftoverLine(kinship: kinship, stop: actions.stop.map { stop in { stop(taskID) } })
            TaskKinshipCaption(text: kinship.dispatcherLine, hint: kinship.dispatcher?.fullName)
            // 「来自待办 t5」:与「由「…」派出」同一档的小字,点不动(先例:不做互相跳转,ADR-0056 第 9 条)
            TaskKinshipCaption(text: entry?.todoNumber.map { "来自待办 t\($0)" })
            TaskKinshipCaption(text: kinship.longChainLine)
            if offersApproval, let approvals = actions.approvals {
                ApprovalBar(taskID: taskID, approvals: approvals)
            }
            if expanded {
                TaskCardDetails(taskID: taskID, entry: entry, actions: actions, usageFeed: usageFeed, showsInstruction: titleIsCut,
                                kinship: kinship) { key, open in
                    onExpansionChange?("\(historyKey)/\(key)", open)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(SurfaceColors.fill))
        // 开合的途中,正在淡出的步骤不画到卡外面去
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: entry?.journalID) { actions.backfill(taskID) }
    }

    private var historyKey: String { "task-\(taskID)" }

    /// 标题那一行读屏念的一句:说明、状态、当前这一步、展开没有
    var spokenSummary: String {
        // 在等时当前这一步就是等待记录,家谱那几句里已经说了
        let step = kinship.awaited == nil ? entry?.currentStep.map { "当前:\(ActivityText(step: $0).line)" } ?? "" : ""
        let head = ["任务", entry?.instruction ?? taskID, entry?.roundLabel ?? "", entry?.stage.title ?? "状态未知", step]
        return (head + kinship.spoken + [expanded ? "已展开" : "已收起"])
            .filter { !$0.isEmpty }.joined(separator: ",")
    }

    private var titleLine: some View {
        HStack(spacing: ActivityMetrics.iconGap) {
            DisclosureChevron(open: expanded)
            Text(entry?.kind ?? "任务").font(DesignTokens.Typography.monoCaption).lineLimit(1).fixedSize()
            CutText(text: entry?.instruction ?? taskID, font: DesignTokens.Typography.body) { titleIsCut = $0 }
            Spacer(minLength: 6)
            // 谁在做:多半与类型同名,同名的不重复写,位置留给说明
            if let worker = entry?.worker, worker != entry?.kind, entry?.stage.isFinished == false {
                Text(worker).font(DesignTokens.Typography.caption).lineLimit(1)
            }
            RoundMark(label: entry?.roundLabel)
            StageBadge(stage: entry?.stage).fixedSize() // 卡窄的时候徽标不许折成两行
        }
        .modifier(HoverBrightenedText()) // 悬停时字提到主色(DESIGN.md「控件的状态」)
        .frame(minHeight: ActivityMetrics.minHitHeight)
        .contentShape(Rectangle())
    }
}

/// 标题正下方那一行写什么。收着、在跑:当前这一步;别的时候是统计。一步都还没有的不出
enum TaskCardSummary: Equatable {
    case step(ActivityText)
    case stats(ActivityStats)

    init?(entry: ChatFeed.TaskEntry?, expanded: Bool) {
        guard let entry, !entry.steps.isEmpty else { return nil }
        if !expanded, let step = entry.currentStep {
            self = .step(ActivityText(step: step))
        } else {
            let stats = ActivityStats(entry.steps.map(ActivityText.init(step:)), running: !entry.stage.isFinished)
            guard !stats.text.isEmpty else { return nil } // 只有等待记录:没有可数的操作
            self = .stats(stats)
        }
    }
}

/// 标题正下方那一行:只是写着,点不动、没有箭头
private struct TaskCardSummaryLine: View {
    let summary: TaskCardSummary

    var body: some View {
        switch summary {
        case .step(let text):
            ActivityLine(text: text)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text.spoken(expanded: nil))
                .transition(.opacity)
        case .stats(let stats):
            ActivityRow(symbol: stats.symbol) { Text(stats.text).fontWeight(.medium).truncationMode(.tail) }
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryText)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stats.text)
                .transition(.opacity)
        }
    }
}

/// 接着做过的任务标「第 N 轮」,写在状态徽标旁边;第一轮什么都不出
struct RoundMark: View {
    let label: String?

    var body: some View {
        if let label {
            Text(label)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

/// 状态徽标:一粒胶囊里的一个词。字是主色,状态的颜色只在淡底上(DESIGN.md「任务卡的六种状态徽标」);「已停止」没有底,字用说明文字的灰。
/// 问卡这类不在六种状态里的(ADR-0063)自己给字与底色
struct StageBadge: View {
    private let text: String
    private let tint: Color?

    init(stage: ChatFeed.TaskEntry.Stage?) {
        text = stage?.title ?? "—"
        tint = Self.tint(for: stage)
    }

    init(_ text: String, tint: Color) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        Text(text)
            .font(DesignTokens.Typography.label)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint ?? .clear))
            .foregroundStyle(tint == nil ? SurfaceColors.secondaryText : SurfaceColors.text)
    }

    /// 状态的淡底;「已停止」与状态未知没有色,不铺底
    private static func tint(for stage: ChatFeed.TaskEntry.Stage?) -> Color? {
        switch stage {
        case .awaitingApproval: SurfaceColors.amberTint
        case .running, .dispatched: SurfaceColors.blueTint
        case .completed: SurfaceColors.greenTint
        case .failed: SurfaceColors.redTint
        case .stopped, nil: nil
        }
    }
}

/// 等放行:问的话与命令块、范围说明、一排按钮(只在这件任务正在等时出现;高危的没有「始终允许」,ADR-0025)。
/// 与状态浮窗上的放行卡是同一套零件(StatusSurface 的 GateCardParts),小一号:命令完整显示,不截断。
/// 只出在任务面板里:卡上在标题与它下面那一行之下、缩进到文字那儿,小窗里在最新一步之下、不缩进;对话窗口里的在审批卡上(ApprovalCover)
struct ApprovalBar: View {
    let taskID: String
    @ObservedObject var approvals: TaskCardApprover
    var indent: CGFloat = ActivityMetrics.childInset

    var body: some View {
        if let pending = approvals.pending.first(where: { $0.taskID == taskID }) {
            VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
                GateReasonText(GateReason(pending.reason), size: .compact)
                GateScopeText(always: pending.alwaysScope)
                ApprovalButtons(pending: pending, approvals: approvals)
            }
            .padding(.leading, indent)
        }
    }
}

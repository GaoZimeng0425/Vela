import AgentCore
import Session
import StatusSurface
import SwiftUI
import TaskBoard

/// 任务卡与审批卡上的手动操作(ADR-0024 4.2 第 6、8 条):放行与停止都不经事件,直接作用到那一次运行;
/// 点开某一步时按会话记录 id 读出那一步的工具结果全文。由组装根接线;没接时按钮不出现。
struct ChatTaskActions {
    /// 放行中心:看有没有在等的、替用户作决定
    let approvals: TaskCardApprover?
    /// 卡上的停止按钮
    let stop: (@MainActor (String) -> Void)?
    /// 读某次运行某一步的工具结果全文(会话记录 id、调用 id);在后台读,读不出为 nil
    let stepDetail: @Sendable (String, String) async -> String?
    /// 读某一步那条回复的用量(会话 id、调用 id,ADR-0026 第 3 节);在后台读,读不出为 nil。
    /// 读法在会话核心(`AgentSessions.stepUsage`),由组装根接进来;不接就读不出
    let stepUsage: @Sendable (String, String) async -> TaskTokenUsage?

    init(approvals: TaskCardApprover?, stop: (@MainActor (String) -> Void)?,
         stepDetail: @escaping @Sendable (String, String) async -> String?,
         stepUsage: @escaping @Sendable (String, String) async -> TaskTokenUsage? = { _, _ in nil }) {
        self.approvals = approvals
        self.stop = stop
        self.stepDetail = stepDetail
        self.stepUsage = stepUsage
    }

    @MainActor static let inert = ChatTaskActions(approvals: nil, stop: nil, stepDetail: { _, _ in nil },
                                                  stepUsage: { _, _ in nil })
}

/// 消息列表里的一张任务卡:默认收成一行(类型、一句话说明、在哪一列、谁在做),在跑时底下多一行小字写当前这一步;
/// 点开是步骤列表(一步一行,开始就出现),再点某一步读出它的真实命令与输出。等放行时任务面板里的卡上出放行 / 拒绝;没结束时收起的那一行上就有停止。
/// 用量一行在展开区(ADR-0026 第 3 节):收起时卡只占一行(任务卡的界面说明 docs/design/task-card.md),浮窗样式一开始就摊开、随开随见
struct TaskCardRow: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let actions: ChatTaskActions
    /// 等放行时卡上出不出按钮。对话窗口的列表里不出:要答的都在盖住输入卡片的审批卡上(ApprovalCover),卡上只留徽标
    let offersApproval: Bool
    /// 点开、收起这张卡的时候说一声(参数是点开没有)。对话窗口借它让列表停住——点开是看历史,列表要是接着跟,
    /// 展开的这一片会把列表拽到底(见 ChatScrollFollow.historyOpened);任务面板的浮窗不传。
    /// 只在点的时候报:一开始就摊开的卡(`startsExpanded`)不报它一开始是开着的,所以传了回调就别同时让它一开始摊开
    let onExpansionChange: ((Bool) -> Void)?
    /// 点开、收起某一步的时候说一声(第几步、点开没有)。任务面板的浮窗借它停住,不把正在看的输出顶走
    let onStepExpansionChange: ((Int, Bool) -> Void)?
    /// 卡上的用量一行从这里读(会话层的 `TaskEntry` 没有用量;桥转交看板的卡时另记一份)
    @ObservedObject var usageFeed: TaskUsageFeed

    @State private var expanded: Bool

    /// startsExpanded:一开始就展开步骤(任务面板的浮窗一个窗只放一件任务,直接摊开)
    init(taskID: String, entry: ChatFeed.TaskEntry?, actions: ChatTaskActions, usageFeed: TaskUsageFeed = .shared,
         offersApproval: Bool = true, startsExpanded: Bool = false, onExpansionChange: ((Bool) -> Void)? = nil,
         onStepExpansionChange: ((Int, Bool) -> Void)? = nil) {
        self.taskID = taskID
        self.entry = entry
        self.actions = actions
        self.usageFeed = usageFeed
        self.offersApproval = offersApproval
        self.onExpansionChange = onExpansionChange
        self.onStepExpansionChange = onStepExpansionChange
        _expanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    expanded.toggle()
                    onExpansionChange?(expanded)
                } label: { summaryLine }
                    .buttonStyle(.plain)
                    .accessibilityLabel(spokenSummary)
                stopButton
            }
            if offersApproval, let approvals = actions.approvals {
                ApprovalBar(taskID: taskID, approvals: approvals)
            }
            if expanded { details }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(DesignTokens.Colors.fill))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 收起行读屏念的一句:说明、状态、当前这一步、展开没有
    var spokenSummary: String {
        ["任务", entry?.instruction ?? taskID, entry?.stage.title ?? "状态未知",
         entry?.currentStep.map { "当前:\($0.line)" } ?? "", expanded ? "已展开" : "已收起"]
            .filter { !$0.isEmpty }.joined(separator: ",")
    }

    private var summaryLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleLine
            // 展开时步骤就在下面,不重复写
            if !expanded, let step = entry?.currentStep {
                Text(step.line)
                    .font(DesignTokens.Typography.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 20)
                    .help(step.line)
            }
        }
        .modifier(HoverBrightenedText()) // 悬停时字亮一档(DESIGN.md「控件的状态」)
        .frame(minHeight: ActivityMetrics.minHitHeight)
        .contentShape(Rectangle())
    }

    private var titleLine: some View {
        HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(DesignTokens.Typography.iconXs)
                .frame(width: 12)
            Text(entry?.kind ?? "任务").font(DesignTokens.Typography.monoCaption).lineLimit(1).fixedSize()
            Text(entry?.instruction ?? taskID)
                .font(DesignTokens.Typography.body)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            // 谁在做:多半与类型同名,同名的不重复写,位置留给说明
            if let worker = entry?.worker, worker != entry?.kind, entry?.stage.isFinished == false {
                Text(worker).font(DesignTokens.Typography.caption).lineLimit(1)
            }
            StageBadge(stage: entry?.stage).fixedSize() // 小窗窄,徽标不许折成两行
        }
    }

    /// 收起行上的停止按钮(任务没结束、接了停止时才有)
    @ViewBuilder
    private var stopButton: some View {
        if let stop = actions.stop, let entry, !entry.stage.isFinished {
            // 与置顶、关闭同一副悬停样子(DESIGN.md「图标按钮」);圆底贴着符号画,不给 28pt 的点击区——会把收起行撑高
            Button { stop(taskID) } label: { Image(systemName: "stop.circle") }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(.secondary)
                .help("停止这件任务")
                .accessibilityLabel("停止任务 \(taskID)")
        }
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let instruction = entry?.instruction {
                Text(instruction).font(DesignTokens.Typography.body).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let usage = usageFeed.usageByTask[taskID] {
                Text(TaskUsageLine.text(usage)).font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
            }
            // 步骤只往后加、不挪位置,拿第几步当身份
            ForEach(Array((entry?.steps ?? []).enumerated()), id: \.offset) { index, step in
                TaskStepLine(step: step, journalID: entry?.journalID, load: actions.stepDetail, loadUsage: actions.stepUsage) {
                    onStepExpansionChange?(index, $0)
                }
            }
            if let conclusion = entry?.conclusion {
                Text(conclusion).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
            }
            if let failure = entry?.failure {
                // 状态颜色只给图标,字不染色
                HStack(alignment: .firstTextBaseline, spacing: ActivityMetrics.iconGap) {
                    Image(systemName: "xmark.circle.fill").font(DesignTokens.Typography.iconSm).foregroundStyle(DesignTokens.Colors.red)
                        .accessibilityLabel("没做成")
                    Text(failure).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
                }
            }
        }
        .padding(.leading, 20)
    }
}

/// 状态徽标:一粒胶囊里的一个词;前五种状态用色,底是与字同色的淡色(DESIGN.md「任务卡的六种状态徽标」),「已停止」不用色
struct StageBadge: View {
    let stage: ChatFeed.TaskEntry.Stage?

    var body: some View {
        Text(stage?.title ?? "—")
            .font(DesignTokens.Typography.label)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint))
            .foregroundStyle(color ?? Color.secondary)
    }

    /// 字色:「已停止」与状态未知没有色,用说明文字的灰
    private var color: Color? {
        switch stage {
        case .awaitingApproval: DesignTokens.Colors.amber
        case .running, .dispatched: DesignTokens.Colors.blue
        case .completed: DesignTokens.Colors.green
        case .failed: DesignTokens.Colors.red
        case .stopped, nil: nil
        }
    }

    /// 底色:与字同色的淡色;没有色时不铺底
    private var tint: Color {
        switch stage {
        case .awaitingApproval: DesignTokens.Colors.amberTint
        case .running, .dispatched: DesignTokens.Colors.blueTint
        case .completed: DesignTokens.Colors.greenTint
        case .failed: DesignTokens.Colors.redTint
        case .stopped, nil: .clear
        }
    }
}

/// 等放行:问的话与命令块、范围说明、一排按钮(只在这件任务正在等时出现;说得清范围的规则才有「始终允许」,ADR-0025)。
/// 与状态浮窗上的放行卡是同一套零件(StatusSurface 的 GateCardParts),小一号:命令完整显示,不截断。
/// 只出在任务面板的任务卡上,收起行之下、缩进到文字那儿;对话窗口里的在审批卡上(ApprovalCover)
struct ApprovalBar: View {
    let taskID: String
    @ObservedObject var approvals: TaskCardApprover

    var body: some View {
        if let pending = approvals.pending.first(where: { $0.taskID == taskID }) {
            VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
                GateReasonText(GateReason(pending.reason), size: .compact)
                if let scope = pending.alwaysScope {
                    GateScopeText(scope)
                }
                ApprovalButtons(pending: pending, approvals: approvals)
            }
            .padding(.leading, 20)
        }
    }
}

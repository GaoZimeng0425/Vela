import Session
import StatusSurface
import SwiftUI

/// 任务卡上的手动操作(ADR-0024 4.2 第 6、8 条):放行与停止都不经事件,直接作用到那一次运行;
/// 点开某一步时按会话记录 id 读出那一步的工具结果全文。由组装根接线;没接时按钮不出现。
struct ChatTaskActions {
    /// 放行挂在任务卡上:看它有没有在等这件任务、替用户作决定
    let approvals: TaskCardApprover?
    /// 卡上的停止按钮
    let stop: (@MainActor (String) -> Void)?
    /// 读某次运行某一步的工具结果全文(会话记录 id、调用 id);在后台读,读不出为 nil
    let stepDetail: @Sendable (String, String) async -> String?

    @MainActor static let inert = ChatTaskActions(approvals: nil, stop: nil, stepDetail: { _, _ in nil })
}

/// 消息列表里的一张任务卡:默认收成一行(类型、一句话说明、在哪一列、谁在做);
/// 点开是步骤列表,再点某一步读出它的工具结果全文。等放行时卡上出放行 / 拒绝;没结束时收起的那一行上就有停止。
struct TaskCardRow: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let actions: ChatTaskActions

    @State private var expanded: Bool

    /// startsExpanded:一开始就展开步骤(任务面板的浮窗一个窗只放一件任务,直接摊开)
    init(taskID: String, entry: ChatFeed.TaskEntry?, actions: ChatTaskActions, startsExpanded: Bool = false) {
        self.taskID = taskID
        self.entry = entry
        self.actions = actions
        _expanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: { summaryLine }
                    .buttonStyle(.plain)
                    .accessibilityLabel("任务 \(taskID),\(entry?.stage.title ?? "状态未知")")
                stopButton
            }
            if let approvals = actions.approvals {
                ApprovalBar(taskID: taskID, approvals: approvals)
            }
            if expanded { details }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(DesignTokens.Colors.fill))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryLine: some View {
        HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(DesignTokens.Typography.iconXs)
                .frame(width: 12)
            Text(entry?.kind ?? "任务").font(DesignTokens.Typography.monoCaption)
            Text(entry?.instruction ?? taskID)
                .font(DesignTokens.Typography.body)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if let worker = entry?.worker, entry?.stage.isFinished == false {
                Text(worker).font(DesignTokens.Typography.caption).foregroundStyle(.tertiary)
            }
            StageBadge(stage: entry?.stage)
        }
        .modifier(HoverBrightenedText())  // 悬停时字亮一档(DESIGN.md「控件的状态」)
        .contentShape(Rectangle())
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
            ForEach(Array((entry?.steps ?? []).enumerated()), id: \.offset) { _, step in
                StepLine(step: step, journalID: entry?.journalID, load: actions.stepDetail)
            }
            if let conclusion = entry?.conclusion {
                Text(conclusion).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
            }
            if let failure = entry?.failure {
                Text(failure).font(DesignTokens.Typography.body).foregroundStyle(DesignTokens.Colors.red).textSelection(.enabled)
            }
        }
        .padding(.leading, 20)
    }
}

/// 状态徽标:一粒胶囊里的一个词;前五种状态用色,底是与字同色的淡色(DESIGN.md「任务卡的六种状态徽标」),「已停止」不用色
private struct StageBadge: View {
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
/// 与状态浮窗上的放行卡是同一套零件(StatusSurface 的 GateCardParts),小一号:命令完整显示,不截断
private struct ApprovalBar: View {
    let taskID: String
    @ObservedObject var approvals: TaskCardApprover

    var body: some View {
        if let pending = approvals.pending.first(where: { $0.taskID == taskID }) {
            VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
                GateReasonText(GateReason(pending.reason), size: .compact)
                if let scope = pending.alwaysScope {
                    GateScopeText(scope)
                }
                GateButtons(
                    size: .compact, shortcuts: false,
                    deny: { approvals.decide(taskID: taskID, approved: false) },
                    alwaysAllow: pending.alwaysScope.map { _ in { approvals.alwaysAllow(taskID: taskID) } },
                    approve: { approvals.decide(taskID: taskID, approved: true) })
            }
            .padding(.leading, 20)
        }
    }
}

/// 一步:工具名 + 一句话;点开在后台读工具结果全文(按调用 id 找)
private struct StepLine: View {
    let step: ChatFeed.TaskEntry.Step
    let journalID: String?
    let load: @Sendable (String, String) async -> String?

    @State private var detail: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                if detail != nil { detail = nil; return }
                guard let journalID, let callID = step.callID, !loading else { return }
                loading = true
                Task {
                    detail = await load(journalID, callID) ?? "读不出这一步的记录"
                    loading = false
                }
            } label: {
                Text("\(step.tool) \(step.note)").lineLimit(1).truncationMode(.middle)
                    // 这一行平时是几乎隐去的灰,悬停时只亮到说明文字的灰
                    .modifier(HoverBrightenedText(rest: .tertiary, hover: .secondary))
            }
            .buttonStyle(.plain)
            .disabled(journalID == nil || step.callID == nil)
            if let detail {
                Text(detail).font(DesignTokens.Typography.monoCaption).textSelection(.enabled)
                    .padding(.leading, 12)
            }
        }
        .font(DesignTokens.Typography.monoCaption)
        .foregroundStyle(.tertiary)
    }
}

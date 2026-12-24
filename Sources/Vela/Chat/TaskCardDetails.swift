import Session
import StatusSurface
import SwiftUI

/// 一件任务摊开的那一片:一步一行、任务说明(标题写不全时)、用量、结论或失败原因。任务卡与任务小窗共用这一套行
struct TaskCardDetails: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let actions: ChatTaskActions
    @ObservedObject var usageFeed: TaskUsageFeed = .shared
    /// 标题写得全时不再写一遍
    var showsInstruction = true
    /// 任务小窗停在最新一步,说明与用量写在步骤上面;卡上步骤紧接在统计下面,说明与用量写在步骤下面
    var stepsLast = false
    var kinship = TaskKinship.none
    /// 点开、收起某一处的时候说一声(见 TaskStepList)
    var onExpansionChange: (String, Bool) -> Void = { _, _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
            if stepsLast {
                about
                origin
                spawned
                steps
                outcome
            } else {
                // 卡上:步骤是统计那一行的子行,左边有线;其余的与步骤的左缘对齐
                let hasSteps = entry?.steps.isEmpty == false
                if hasSteps { steps.modifier(ActivityRail()) }
                Group(subviews: Group { about; spawned; outcome }) { rest in
                    if !rest.isEmpty {
                        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) { rest }
                            .padding(.leading, ActivityMetrics.childInset)
                            .padding(.top, hasSteps ? DesignTokens.Spacing.sm : 0) // 与最后一步隔开一档,看着不像又一步
                    }
                }
            }
        }
    }

    /// 「它派出的 N 件」:与前后别的节隔开一档
    private var spawned: some View {
        let hasAbout = showsInstruction && entry?.instruction != nil || usageFeed.usageByTask[taskID] != nil
            || stepsLast && (kinship.dispatcherLine != nil || kinship.longChainLine != nil)
        let hasAfter = stepsLast || entry?.conclusion != nil || entry?.failure != nil
        return TaskSpawnedList(kinship: kinship)
            .padding(.top, hasAbout ? DesignTokens.Spacing.sm : 0)
            .padding(.bottom, hasAfter ? DesignTokens.Spacing.sm : 0)
    }

    /// 浮窗没有卡上那几行小字,写在步骤上面
    @ViewBuilder
    private var origin: some View {
        if let line = kinship.dispatcherLine { Text(line).help(kinship.dispatcher?.fullName ?? line).modifier(OriginText()) }
        if let line = kinship.longChainLine { Text(line).modifier(OriginText()) }
    }

    private var steps: some View {
        TaskStepList(steps: entry?.steps ?? [], journalID: entry?.journalID, actions: actions, onExpansionChange: onExpansionChange)
    }

    /// 结论、失败原因
    @ViewBuilder
    private var outcome: some View {
        Group {
            if let conclusion = entry?.conclusion {
                Text(conclusion).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
            }
            if let failure = entry?.failure {
                // 状态颜色只给图标,字不染色
                HStack(alignment: .firstTextBaseline, spacing: ActivityMetrics.iconGap) {
                    Image(systemName: "xmark.circle.fill").font(DesignTokens.Typography.iconSm).foregroundStyle(SurfaceColors.red)
                        .accessibilityLabel(entry?.stage.title ?? "失败")
                    Text(failure).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
                }
            }
            // 刚派出去的:点开也要看得出点开了
            if entry?.steps.isEmpty != false, entry?.conclusion == nil, entry?.failure == nil {
                Text("还没有步骤").font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText)
            }
        }
    }

    @ViewBuilder
    private var about: some View {
        if showsInstruction, let instruction = entry?.instruction {
            Text(instruction).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText).textSelection(.enabled)
        }
        if let usage = usageFeed.usageByTask[taskID] {
            Text(TaskUsageLine.text(usage)).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
        }
    }
}

private struct OriginText: ViewModifier {
    func body(content: Content) -> some View {
        content.font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText).lineLimit(1).truncationMode(.tail)
    }
}

/// 一行字,放不下就截断,并说一声截没截断。排版不会说自己截没截断,拿不受宽度限制的同一行字量一遍来比
struct CutText: View {
    let text: String
    let font: Font
    let onCut: (Bool) -> Void
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0

    var body: some View {
        Text(text).font(font).lineLimit(1).truncationMode(.tail)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shown = $0 }
            .background(alignment: .leading) {
                Text(text).font(font).lineLimit(1).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { full = $0 }
                    .hidden()
            }
            .onChange(of: shown > 0 && full > shown + 0.5) { onCut($1) }
    }
}

/// 停止这件任务的图标按钮(没结束、接了停止时才有)
struct TaskStopButton: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let stop: (@MainActor (String) -> Void)?
    /// 悬停看的话:派出去的还有没做完的,说明会一起停几件
    var hint = TaskKinship.none.stopHint

    var body: some View {
        if let stop, let entry, !entry.stage.isFinished {
            // 与置顶、关闭同一副悬停样子(DESIGN.md「图标按钮」);点击区 20×20,正好是收起行的高,给 28pt 会把它撑高
            Button { stop(taskID) } label: {
                Image(systemName: "stop.circle")
                    .frame(width: ActivityMetrics.minHitHeight, height: ActivityMetrics.minHitHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CapsuleButtonStyle())
            .foregroundStyle(SurfaceColors.secondaryText)
            .help(hint)
            .accessibilityLabel("停止任务 \(taskID)")
        }
    }
}

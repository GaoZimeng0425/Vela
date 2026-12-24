import Session
import StatusSurface
import SwiftUI

/// 一件任务摊开的那一片:任务说明、用量、一步一行、结论或失败原因。任务卡与任务小窗共用这一套行
struct TaskCardDetails: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let actions: ChatTaskActions
    @ObservedObject var usageFeed: TaskUsageFeed = .shared
    /// 任务小窗的标题写得全时不再写一遍
    var showsInstruction = true
    /// 点开、收起某一步的时候说一声(第几步、点开没有)。任务小窗借它停住,不把正在看的输出顶走
    var onStepExpansionChange: ((Int, Bool) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsInstruction, let instruction = entry?.instruction {
                Text(instruction).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText).textSelection(.enabled)
            }
            if let usage = usageFeed.usageByTask[taskID] {
                Text(TaskUsageLine.text(usage)).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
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
                    Image(systemName: "xmark.circle.fill").font(DesignTokens.Typography.iconSm).foregroundStyle(SurfaceColors.red)
                        .accessibilityLabel("没做成")
                    Text(failure).font(DesignTokens.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
                }
            }
        }
    }
}

/// 停止这件任务的图标按钮(没结束、接了停止时才有)
struct TaskStopButton: View {
    let taskID: String
    let entry: ChatFeed.TaskEntry?
    let stop: (@MainActor (String) -> Void)?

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
            .help("停止这件任务")
            .accessibilityLabel("停止任务 \(taskID)")
        }
    }
}

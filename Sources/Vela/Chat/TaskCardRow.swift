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

    @State private var expanded = false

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
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summaryLine: some View {
        HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 12)
            Text(entry?.kind ?? "任务").font(.system(size: 11, weight: .semibold, design: .monospaced))
            Text(entry?.instruction ?? taskID)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if let worker = entry?.worker, entry?.stage.isFinished == false {
                Text(worker).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            StageBadge(stage: entry?.stage)
        }
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
    }

    /// 收起行上的停止按钮(任务没结束、接了停止时才有)
    @ViewBuilder
    private var stopButton: some View {
        if let stop = actions.stop, let entry, !entry.stage.isFinished {
            Button { stop(taskID) } label: { Image(systemName: "stop.circle") }
                .buttonStyle(.borderless)
                .help("停止这件任务")
                .accessibilityLabel("停止任务 \(taskID)")
        }
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let instruction = entry?.instruction {
                Text(instruction).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ForEach(Array((entry?.steps ?? []).enumerated()), id: \.offset) { _, step in
                StepLine(step: step, journalID: entry?.journalID, load: actions.stepDetail)
            }
            if let conclusion = entry?.conclusion {
                Text(conclusion).font(.system(size: 12)).foregroundStyle(.primary).textSelection(.enabled)
            }
            if let failure = entry?.failure {
                Text(failure).font(.system(size: 12)).foregroundStyle(.red.opacity(0.85)).textSelection(.enabled)
            }
        }
        .padding(.leading, 20)
    }
}

/// 列名徽标
private struct StageBadge: View {
    let stage: ChatFeed.TaskEntry.Stage?

    var body: some View {
        Text(stage?.title ?? "—")
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.22)))
            .foregroundStyle(color)
    }

    private var color: Color {
        switch stage {
        case .awaitingApproval: .orange
        case .running, .dispatched: .blue
        case .completed: .green
        case .failed: .red
        case .stopped, nil: .gray
        }
    }
}

/// 等放行:原因 + 拒绝 / 始终允许 / 放行(只在这件任务正在等时出现;说得清范围的规则才有「始终允许」,ADR-0025)。
/// 三个按钮的次序与状态浮窗上那张卡一致:拒绝在最左,放行在最右
private struct ApprovalBar: View {
    let taskID: String
    @ObservedObject var approvals: TaskCardApprover

    var body: some View {
        if let pending = approvals.pending.first(where: { $0.taskID == taskID }) {
            VStack(alignment: .leading, spacing: 6) {
                Text(pending.reason).font(.system(size: 12)).foregroundStyle(.orange).lineLimit(2)
                HStack(spacing: 8) {
                    // 点之前说清「始终允许」管多大范围
                    if let scope = pending.alwaysScope {
                        Text("「始终允许」会记住:\(scope)").font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(2)
                    }
                    Spacer(minLength: 6)
                    // 不挂回车快捷键:输入框回车、输入法上屏可能误放行;两件在等时回车给谁也说不清
                    ApprovalButton(title: "拒绝", systemImage: "xmark", text: .white.opacity(0.85), fill: Color.white.opacity(0.10)) {
                        approvals.decide(taskID: taskID, approved: false)
                    }
                    if pending.alwaysScope != nil {
                        ApprovalButton(title: "始终允许", systemImage: "checkmark.circle", text: voiceAmber, fill: voiceAmber.opacity(0.22)) {
                            approvals.alwaysAllow(taskID: taskID)
                        }
                        .help("以后同一条规则不再问;可以在设置的「始终允许」里撤销")
                    }
                    ApprovalButton(title: "放行", systemImage: "checkmark", text: approveGreen, fill: approveGreen.opacity(0.26)) {
                        approvals.decide(taskID: taskID, approved: true)
                    }
                }
            }
            .padding(.leading, 20)
        }
    }
}

/// 放行条上的胶囊按钮:同色的字 + 淡淡一层同色底,与状态浮窗放行卡上的按钮同一套画法(StatusSurface 的 GateCapsuleButton),
/// 小一号;按下时整颗变淡
private struct ApprovalButton: View {
    let title: String
    let systemImage: String
    let text: Color
    let fill: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .frame(height: 15)
                .foregroundStyle(text)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(fill))
        }
        .buttonStyle(ApprovalPressStyle())
    }
}

/// 按下时整颗变淡(系统默认的按钮样式会自带高亮底,盖掉胶囊自己的底色)
private struct ApprovalPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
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
            }
            .buttonStyle(.plain)
            .disabled(journalID == nil || step.callID == nil)
            if let detail {
                Text(detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(.leading, 12)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.tertiary)
    }
}

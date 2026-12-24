import Session
import StatusSurface
import SwiftUI
import TaskBoard

/// 任务卡上的一步:一行(见 ActivityLine),点开在后台读真实命令与输出,连同那条回复的用量(按调用 id 找,ADR-0026 第 3 节)。
/// 还在跑的时候点开,看到的是命令;这一步走完了再读一遍,补上输出
struct TaskStepLine: View {
    let step: ChatFeed.TaskEntry.Step
    let journalID: String?
    let load: @Sendable (String, String) async -> String?
    let loadUsage: @Sendable (String, String) async -> TaskTokenUsage?
    /// 点开、收起说一声
    let onToggle: (Bool) -> Void

    @State private var open = false
    @State private var full: String?
    @State private var usage: TaskTokenUsage?

    /// 点开着的时候,这一步的状态一变就重读
    private struct Reading: Equatable {
        let open: Bool
        let state: ActivityText.State
    }

    var body: some View {
        let text = ActivityText(step: step)
        VStack(alignment: .leading, spacing: 2) {
            Button {
                open.toggle()
                onToggle(open)
            } label: {
                ActivityLine(text: text, isActive: canOpen)
            }
            .buttonStyle(.plain)
            .disabled(!canOpen)
            .accessibilityLabel(text.spoken(expanded: canOpen ? open : nil))
            if open {
                Group {
                    Text(full ?? "正在读这一步的记录…").font(DesignTokens.Typography.monoCaption).textSelection(.enabled)
                    // 没回报用量(旧任务、接口没报)不显示
                    if let usage { Text(TaskUsageLine.text(usage)).font(DesignTokens.Typography.caption) }
                }
                .foregroundStyle(SurfaceColors.secondaryText)
                .padding(.leading, ActivityMetrics.iconWidth + ActivityMetrics.iconGap)
            }
        }
        .task(id: Reading(open: open, state: step.state)) {
            guard open, let journalID, let callID = step.callID else { return }
            let detail = await load(journalID, callID)
            let spent = await loadUsage(journalID, callID)
            guard !Task.isCancelled else { return }
            full = detail ?? "读不出这一步的记录"
            usage = spent
        }
    }

    /// 早先的进度没有调用 id、会话记录还没建出来的点不开
    private var canOpen: Bool { journalID != nil && step.callID != nil }
}

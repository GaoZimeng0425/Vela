import AgentCore
import Session
import StatusSurface
import SwiftUI
import TaskBoard

/// 一步:一行(见 ActivityLine),点开在后台读它当时说的那句话、真实命令与输出,连同那条回复的用量(按调用 id 找,ADR-0026 第 3 节)。
/// 任务卡、任务小窗的步骤与对话里主 Agent 自己的工具行都用它。还在跑的时候点开,看到的是命令;走完了再读一遍,补上输出
struct TaskStepLine: View {
    let text: ActivityText
    /// 会话记录 id 与调用 id:早先的进度没有调用 id、会话记录还没建出来的点不开
    let journalID: String?
    let callID: String?
    let actions: ChatTaskActions
    let open: Bool
    let toggle: () -> Void

    @State private var read: Read?
    @Environment(\.disclosureMotion) private var motion

    /// 点开着的时候,这一步走到哪了一变就重读
    private struct Reading: Equatable {
        let open: Bool
        let phase: ToolPhase
    }

    /// 读到的一步;读不出时没有记录
    private struct Read {
        let record: TaskStepRecord?
        let usage: TaskTokenUsage?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
            // 点不开的不做成按钮:系统会把禁用的按钮整个压淡,字就看不清了
            if canOpen {
                DisclosureButton(toggle: toggle) { ActivityLine(text: text, isActive: true) }
                    .accessibilityLabel(text.spoken(expanded: open))
            } else {
                ActivityLine(text: text, isActive: false).accessibilityElement(children: .ignore).accessibilityLabel(text.spoken(expanded: nil))
            }
            if open {
                content
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous).fill(SurfaceColors.fill))
                    .padding(.leading, ActivityMetrics.childInset)
                    .transition(.opacity)
            }
        }
        .task(id: Reading(open: open, phase: text.phase)) {
            guard open, let journalID, let callID else { return }
            let record = await actions.stepDetail(journalID, callID)
            let usage = await actions.stepUsage(journalID, callID)
            guard !Task.isCancelled else { return }
            // 读到了才有的那几行,也照开合的样子长出来
            Disclosure.animate(in: motion) { read = Read(record: record, usage: usage) }
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let read {
                let shown = read.record.map(Self.text) ?? AttributedString(["读不出这一步的记录", text.reason].compactMap(\.self).joined(separator: ":"))
                Text(shown).textSelection(.enabled).accessibilityLabel(String(shown.characters))
                // 没回报用量(旧任务、接口没报)不显示
                if let usage = read.usage { Text(TaskUsageLine.text(usage)) }
            } else {
                Text("正在读这一步的记录…")
            }
        }
        .font(DesignTokens.Typography.caption)
        .foregroundStyle(SurfaceColors.secondaryText)
    }

    /// 依次是它当时说的那句话、真实命令、输出:一整段,能一次选中复制;没有的不留空行
    static func text(_ record: TaskStepRecord) -> AttributedString {
        func part(_ text: String?, _ font: Font, _ color: Color) -> AttributedString? {
            text.map { AttributedString($0, attributes: AttributeContainer().font(font).foregroundColor(color)) }
        }
        let mono = DesignTokens.Typography.monoCaption
        let ran = [part(record.input, mono, SurfaceColors.text), part(record.output ?? TaskStepRecord.noOutputYet, mono, SurfaceColors.secondaryText)]
            .compactMap(\.self)
        let terminal = ran.dropFirst().reduce(ran.first ?? AttributedString()) { $0 + AttributedString("\n") + $1 }
        guard let said = part(record.said, DesignTokens.Typography.body, SurfaceColors.text) else { return terminal }
        return said + AttributedString("\n\n") + terminal
    }

    private var canOpen: Bool { journalID != nil && callID != nil }
}

/// 步骤多的时候先显示最近的几步(任务卡、任务小窗)
enum TaskStepFold {
    static let limit = 16

    /// 从第几步露起。用户点开着的步不折进去:他正在看
    static func firstShown(count: Int, opened: Set<Int>, showsAll: Bool) -> Int {
        showsAll ? 0 : min(max(0, count - limit), opened.min() ?? count)
    }
}

/// 一件任务的步骤,一步一行。超过 16 步先显示最近的,上面一行「前面还有 N 步」,点了全展开
struct TaskStepList: View {
    let steps: [ChatFeed.TaskEntry.Step]
    let journalID: String?
    let actions: ChatTaskActions
    /// 点开、收起某一处的时候说一声(这一处的记号、点开没有)。任务小窗借它停住,不把正在看的输出顶走
    var onExpansionChange: (String, Bool) -> Void = { _, _ in }

    @State private var opened: Set<Int> = []
    @State private var showsAll = false

    var body: some View {
        let first = TaskStepFold.firstShown(count: steps.count, opened: opened, showsAll: showsAll)
        VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
            if first > 0 {
                DisclosureButton {
                    showsAll = true
                    onExpansionChange("steps", true)
                } label: {
                    Text("前面还有 \(first) 步").font(DesignTokens.Typography.body)
                        .modifier(HoverBrightenedText())
                        .frame(maxWidth: .infinity, minHeight: ActivityMetrics.minHitHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("前面还有 \(first) 步,全部展开")
            }
            // 步骤只往后加、不挪位置,拿第几步当身份
            ForEach(Array(steps.enumerated().dropFirst(first)), id: \.offset) { index, step in
                TaskStepLine(text: ActivityText(step: step), journalID: journalID, callID: step.callID, actions: actions,
                             open: opened.contains(index)) {
                    let opens = !opened.contains(index)
                    opened = opened.symmetricDifference([index])
                    onExpansionChange("step-\(index)", opens)
                }
            }
        }
    }
}

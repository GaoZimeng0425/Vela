import AgentCore
import Session
import StatusSurface
import SwiftUI

/// 界面预览:对话窗口里的各种组件
struct PreviewChatSections: View {
    let samples: PreviewSamples

    var body: some View {
        PreviewGroupTitle("对话窗口")
        PreviewSection(title: "消息气泡", caption: "你说的靠右,回复靠左;底下写着时间,语音说的也标出来", ground: .window) {
            VStack(spacing: DesignTokens.Spacing.md) {
                ForEach(samples.conversation.filter { !Self.isTool($0) }) { ChatRow(kind: $0.kind, time: $0.time) }
            }
        }
        PreviewSection(title: "消息里的附件", caption: "随话带的图片出缩略图,别的出图标与名字;点一下在访达里找到它", ground: .window) {
            MessageAttachments(attachments: [
                .init(name: "周报.pdf", isImage: false, thumbnail: nil, originalPath: nil),
                .init(name: "会议纪要", isImage: false, thumbnail: nil, originalPath: nil),
            ])
        }
        PreviewSection(title: "工具步骤", caption: "主 Agent 每调一次工具一行:成功、失败、还在做", ground: .window) {
            VStack(alignment: .leading, spacing: ActivityMetrics.rowSpacing) {
                ForEach(steps) { step($0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        PreviewSection(title: "工具组", caption: "连着的几步并成一组:还在做时写最近一步,做完换成统计,点开看每一步", ground: .window) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                group(steps, closed: false)
                group(Array(steps.prefix(2)), closed: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true) // 底板有最小高度,多出来的别让组里那根竖线撑长
        }
        PreviewSection(title: "工具卡", caption: "日程、待办、定时查出来的列成一张卡,留在原来的位置;先露 5 行,按钮等于替你说一句", ground: .window) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(PreviewSamples.toolCards, id: \.title) { card in
                    ToolCardRow(card: card, isDetailOpen: false, actions: ToolCardActions(said: PreviewSamples.saidOnCards)) { EmptyView() }
                }
            }
        }
        PreviewSection(title: "任务卡", caption: "派出去的活一件一张:在跑、等放行、完成、失败", ground: .window) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(PreviewSamples.taskEntries, id: \.taskID) { task in
                    TaskCardRow(taskID: task.taskID, entry: task, actions: samples.taskActions, offersApproval: false)
                }
            }
        }
        PreviewSection(title: "审批卡", caption: "有事要你点头时盖住输入框,一次一张,答完收走", ground: .window) {
            PreviewCover(samples: samples) { await samples.askForApproval() }
        }
        PreviewSection(title: "问卡", caption: "Vela 拿不准时盖住输入框让你选:单选点一下、多选打勾再确定、也能自己写或跳过", ground: .window) {
            PreviewCover(samples: samples) { await samples.askQuestion() }
        }
        PreviewSection(title: "输入框", caption: "回车发送;点话筒开始录音,卡片底上亮起一片光", ground: .window) {
            VStack(spacing: DesignTokens.Spacing.md) {
                composer(isCovered: false)
                ComposerCard(input: samples.recordingInput, voice: samples.recordingVoice, permissions: samples.permissions,
                             modelInfo: samples.modelInfo, openSelector: .constant(nil), isRunning: false, isCovered: false,
                             voiceLevel: { PreviewSamples.speakingLevel(at: .now) }) { _, _, _ in }
                    .disabled(true) // 样例整张停用:点了没有真实效果
            }
        }
        PreviewSection(title: "命令弹窗", caption: "在输入框里打 / 或 $ 时弹出,边打边筛", ground: .window) {
            ComposerMenuList(model: samples.commandMenu)
        }
        PreviewSection(title: "权限档下拉单", caption: "点输入框下方的权限档弹出,三档从紧到松", ground: .window) {
            PermissionMenuList(options: samples.permissions, highlighted: .constant(1)) { _ in }
        }
    }

    private var steps: [ChatFeed.Message] { samples.conversation.filter(Self.isTool) }

    private static func isTool(_ message: ChatFeed.Message) -> Bool {
        if case .tool = message.kind { true } else { false }
    }

    private func group(_ messages: [ChatFeed.Message], closed: Bool) -> some View {
        ToolGroup(messages: messages, closed: closed, open: closed, toggle: {}, row: step)
    }

    /// 与对话窗口里的工具行同一个视图,收着
    @ViewBuilder
    private func step(_ message: ChatFeed.Message) -> some View {
        if let text = ActivityText(tool: message.kind) {
            TaskStepLine(text: text, journalID: "preview", callID: message.toolCallID, actions: samples.taskActions, open: false) {}
        }
    }

    private func composer(isCovered: Bool) -> some View { PreviewComposer(samples: samples, isCovered: isCovered) }
}

/// 输入卡片:整张停用,输入框不拿焦点、收不到字
private struct PreviewComposer: View {
    let samples: PreviewSamples
    let isCovered: Bool

    var body: some View {
        ComposerCard(input: samples.input, voice: samples.voice, permissions: samples.permissions, modelInfo: samples.modelInfo,
                     openSelector: .constant(nil), isRunning: false, isCovered: isCovered) { _, _, _ in }
            .disabled(true)
    }
}

/// 盖在输入卡片上的卡(审批卡或问卡):位置与高矮都由对话窗口那一套接线定;`hang` 把样例的那张卡挂出去
private struct PreviewCover: View {
    let samples: PreviewSamples
    @State private var overhang: CGFloat = 0
    let hang: @MainActor () async -> Void

    var body: some View {
        WaitingCover(approvals: samples.approvals, questions: samples.questions) { covering in
            PreviewComposer(samples: samples, isCovered: covering != nil)
        }
        .frame(height: 220, alignment: .bottom) // 卡比输入卡片高,往上长的那一截要有地方
        .modifier(ComposerCoverHookup(approvals: samples.approvals, questions: samples.questions, tasks: samples.tasks.tasks,
                                      voice: samples.voice, parkedWords: { nil }, overhang: $overhang) {})
        .task { await hang() }
    }
}

/// 界面预览:浮在桌面上的小窗
struct PreviewFloatingSections: View {
    let samples: PreviewSamples
    @State private var taskWindowHeight: CGFloat = 200

    var body: some View {
        PreviewGroupTitle("桌面上的小窗")
        PreviewSection(title: "任务小窗", caption: "一件任务一扇,停在最新一步;左上角空着的地方是系统的关闭键") {
            TaskFloatingWindow(title: TaskPanelLayout.title(PreviewSamples.runningTask), hint: PreviewSamples.runningTask.instruction,
                               settings: samples.taskPanel, feed: samples.tasks, taskID: PreviewSamples.runningTask.taskID,
                               actions: samples.taskActions) { taskWindowHeight = $0 }
                .frame(width: 340, height: taskWindowHeight)
        }
        PreviewSection(title: "对话小卡", caption: "对话窗口关着时出:在跑的写做到哪儿,收尾的带标记留到你打开;按住能拖走,点一下展开对话窗口") {
            VStack(spacing: DesignTokens.Spacing.md) {
                ChatMiniCard(status: ChatMiniStatus(messages: samples.conversation, draftID: nil, isAsking: false))
                ChatMiniCard(status: ChatMiniStatus(asked: "整理下载文件夹", outcome: .done, detail: "都归好了"))
                ChatMiniCard(status: ChatMiniStatus(asked: "整理下载文件夹", outcome: .stopped))
                ChatMiniCard(status: ChatMiniStatus(asked: "整理下载文件夹", outcome: .unfinished, detail: "连不上模型"))
            }
        }
        PreviewSection(title: "指点工具栏", caption: "按住 Agent 键说话时浮在状态浮窗旁;亮着的是正装填的工具") {
            PointingToolbarView(model: samples.pointing)
        }
    }
}

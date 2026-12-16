import Session
import SwiftUI

/// 任务面板的外框:标题、置顶开关、关闭键;卡片底色与对话窗口同一套。整块背景都能拖动窗口。
struct TaskPanelChrome<Content: View>: View {
    let title: String
    @ObservedObject var settings: TaskPanelSettings
    let onClose: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Button { settings.togglePin() } label: {
                    Image(systemName: settings.isPinned ? "pin.fill" : "pin").font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(settings.isPinned ? Color.primary : Color.secondary)
                .help(settings.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
                .accessibilityLabel(settings.isPinned ? "取消置顶" : "置顶任务面板")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("关闭(任务照跑;要停任务点卡上的停止)")
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)
            content
        }
        .background(ChatCardBackground())
        .clipShape(RoundedRectangle(cornerRadius: TaskPanelStyleMetrics.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: TaskPanelStyleMetrics.radius, style: .continuous)
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }
}

enum TaskPanelStyleMetrics {
    static let radius: CGFloat = 18
}

/// 列表:在跑的排上面,已结束的收在下面
struct TaskListPanel: View {
    @ObservedObject var feed: ChatFeed
    let actions: ChatTaskActions

    var body: some View {
        let groups = TaskPanelLayout.list(Array(feed.tasks.values))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if groups.active.isEmpty && groups.finished.isEmpty { TaskPanelEmpty() }
                ForEach(groups.active, id: \.taskID) { card($0) }
                if !groups.finished.isEmpty {
                    Text("已结束").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary).padding(.top, 6)
                    ForEach(groups.finished, id: \.taskID) { card($0) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(minWidth: 300, minHeight: 200)
    }

    private func card(_ entry: ChatFeed.TaskEntry) -> some View {
        TaskCardRow(taskID: entry.taskID, entry: entry, actions: actions)
    }
}

/// 分列:看板的六列横排
struct TaskColumnsPanel: View {
    @ObservedObject var feed: ChatFeed
    let actions: ChatTaskActions

    var body: some View {
        let columns = TaskPanelLayout.columns(Array(feed.tasks.values))
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(columns, id: \.stage) { column in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(column.stage.title) \(column.tasks.count)")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(column.tasks, id: \.taskID) { entry in
                                    TaskCardRow(taskID: entry.taskID, entry: entry, actions: actions)
                                }
                            }
                        }
                    }
                    .frame(width: 240)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(minWidth: 520, minHeight: 240)
    }
}

/// 浮窗:一扇只放一件任务,步骤直接摊开
struct TaskFloatingPanel: View {
    @ObservedObject var feed: ChatFeed
    let taskID: String
    let actions: ChatTaskActions

    var body: some View {
        ScrollView {
            TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: actions, startsExpanded: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
        }
        .frame(minWidth: 260, minHeight: 120)
    }
}

private struct TaskPanelEmpty: View {
    var body: some View {
        Text("还没有任务。主 Agent 派出的活会出现在这里。")
            .font(.system(size: 12)).foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }
}

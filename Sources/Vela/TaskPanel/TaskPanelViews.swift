import Session
import StatusSurface
import SwiftUI

/// 面板的留白与点击区:这些数值 DESIGN.md 没配令牌,具名放在这里,不散在视图里。
private enum TaskPanelMetrics {
    /// 窗口级大卡的留白(DESIGN.md「Layout·卡的留白」):标题行左右 20、顶 18、与列表之间 8
    static let titleInset: CGFloat = 20
    static let titleTopInset: CGFloat = 18
    static let titleToContent: CGFloat = 8
    /// 列表左右 18;底部 12(底 10–12 的上限)
    static let listInset: CGFloat = 18
    static let bottomInset: CGFloat = 12
    /// 浮窗是浮在桌面上的小卡,左右留白与状态浮窗同档(22)
    static let floatingInset: CGFloat = 22
    /// 图标按钮的点击区(DESIGN.md「图标按钮」:28pt)
    static let iconButtonSize: CGFloat = 28
}

/// 任务面板的外框:标题、置顶开关、关闭键;玻璃底是全应用同一张方子(DESIGN.md「玻璃怎么画」)。整块背景都能拖动窗口。
struct TaskPanelChrome<Content: View>: View {
    let title: String
    /// 标题放不下时悬停看的全文;没有就是标题自己
    var hint: String?
    @ObservedObject var settings: TaskPanelSettings
    let onClose: () -> Void
    /// 卡的圆角:列表与分列是窗口级的大卡(30);浮窗是浮在桌面上的小卡,低一档(24,DESIGN.md「Shapes」)
    var radius: CGFloat = DesignTokens.Radius.window
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack").font(DesignTokens.Typography.iconSm).foregroundStyle(.secondary)
                Text(title).font(DesignTokens.Typography.bodyStrong).lineLimit(1).truncationMode(.tail).help(hint ?? title)
                Spacer(minLength: 8)
                Button { settings.togglePin() } label: {
                    Image(systemName: settings.isPinned ? "pin.fill" : "pin").font(DesignTokens.Typography.iconSm)
                        .frame(width: TaskPanelMetrics.iconButtonSize, height: TaskPanelMetrics.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(settings.isPinned ? Color.primary : Color.secondary)
                .help(settings.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
                .accessibilityLabel(settings.isPinned ? "取消置顶" : "置顶任务面板")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(DesignTokens.Typography.iconSm)
                        .frame(width: TaskPanelMetrics.iconButtonSize, height: TaskPanelMetrics.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(.secondary)
                .help("关闭(任务照跑;要停任务点卡上的停止)")
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, TaskPanelMetrics.titleInset)
            .padding(.top, TaskPanelMetrics.titleTopInset)
            .padding(.bottom, TaskPanelMetrics.titleToContent)
            content
        }
        // 面板是透明窗口、hasShadow = true:阴影由系统跟着卡片轮廓画,这里不自己再画一遍
        .modifier(GlassCard(radius: radius, castsShadow: false))
        // GlassCard 只画底:滚过的任务卡自己裁进圆角
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }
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
                    Text("已结束").font(DesignTokens.Typography.label).foregroundStyle(.secondary).padding(.top, 6)
                    ForEach(groups.finished, id: \.taskID) { card($0) }
                }
            }
            .padding(.horizontal, TaskPanelMetrics.listInset)
            .padding(.bottom, TaskPanelMetrics.bottomInset)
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
                            .font(DesignTokens.Typography.label).foregroundStyle(.secondary)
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
            .padding(.horizontal, TaskPanelMetrics.listInset)
            .padding(.bottom, TaskPanelMetrics.bottomInset)
        }
        .frame(minWidth: 520, minHeight: 240)
    }
}

/// 浮窗:一扇只放一件任务,步骤直接摊开(与对话窗口的任务卡同一套行)。停在最新一步,
/// 用户自己往上翻、点开某一步时不抢:谁动的由 ChatScrollFollow 认,与对话窗口的消息列表同一套规则
struct TaskFloatingPanel: View {
    @ObservedObject var feed: ChatFeed
    let taskID: String
    let actions: ChatTaskActions
    @State private var scratch = FollowScratch()

    private static var endID: String { "end" }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: actions, startsExpanded: true,
                                onStepExpansionChange: stepToggled)
                        .padding(.horizontal, TaskPanelMetrics.floatingInset)
                    Color.clear.frame(height: TaskPanelMetrics.bottomInset).id(Self.endID)
                }
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                switch scratch.follow.geometryChanged(from: old, to: new, now: .now) {
                case .none, .userMoved: break
                case .catchUp, .realign: scrollToEnd(proxy)
                }
            }
        }
        .frame(minWidth: 260, minHeight: 120)
    }

    private func stepToggled(_ index: Int, open: Bool) {
        if open { scratch.follow.historyOpened("step-\(index)") } else { scratch.follow.historyClosed("step-\(index)") }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        guard !scratch.follow.handIsOn(now: .now) else { return }
        scratch.follow.noteScrollRequested() // 接下来那一拍是它自己滚过去的结果,别当成用户挪的
        proxy.scrollTo(Self.endID, anchor: .bottom)
    }
}

/// 滚动的判定放引用类型里:用户滚动时每拍都在改,不该让视图跟着重算
@MainActor
private final class FollowScratch {
    var follow = ChatScrollFollow()
}

private struct TaskPanelEmpty: View {
    var body: some View {
        Text("还没有任务。主 Agent 派出的活会出现在这里。")
            .font(DesignTokens.Typography.body).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }
}

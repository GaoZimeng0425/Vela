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
    /// 浮窗里状态那一行、放行条、步骤之间
    static let floatingSpacing: CGFloat = 6
    /// 图标按钮的点击区(DESIGN.md「图标按钮」:28pt)
    static let iconButtonSize: CGFloat = 28
    /// 浮窗里不跟着滚的部分多高:标题那一条(连上下留白)、状态与停止那一行
    static let floatingFixedHeight = titleTopInset + iconButtonSize + titleToContent + ActivityMetrics.minHitHeight + floatingSpacing
}

/// 任务面板的外框:标题、置顶开关、关闭键;玻璃底是全应用同一张方子(DESIGN.md「玻璃怎么画」)。整块背景都能拖动窗口。
struct TaskPanelChrome<Content: View>: View {
    let title: String
    /// 标题放不下时悬停看的全文;没有就是标题自己
    var hint: String?
    /// 标题放不放得下,变了说一声(放不下 = true)。小窗借它决定里面要不要再写一行全文
    var onTitleCut: (Bool) -> Void = { _ in }
    @ObservedObject var settings: TaskPanelSettings
    let onClose: () -> Void
    /// 卡的圆角:列表与分列是窗口级的大卡(30);浮窗是浮在桌面上的小卡,低一档(24,DESIGN.md「Shapes」)
    var radius: CGFloat = DesignTokens.Radius.window
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack").font(DesignTokens.Typography.iconSm).foregroundStyle(SurfaceColors.secondaryText)
                TaskPanelTitle(text: title, onCut: onTitleCut).help(hint ?? title)
                Spacer(minLength: 8)
                Button { settings.togglePin() } label: {
                    Image(systemName: settings.isPinned ? "pin.fill" : "pin").font(DesignTokens.Typography.iconSm)
                        .frame(width: TaskPanelMetrics.iconButtonSize, height: TaskPanelMetrics.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(settings.isPinned ? Color.primary : SurfaceColors.secondaryText)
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
            .frame(height: TaskPanelMetrics.iconButtonSize)
            .padding(.horizontal, TaskPanelMetrics.titleInset)
            .padding(.top, TaskPanelMetrics.titleTopInset)
            .padding(.bottom, TaskPanelMetrics.titleToContent)
            content
        }
        // 面板是透明窗口、hasShadow = true:阴影由系统跟着卡片轮廓画,这里不自己再画一遍
        .modifier(GlassCard(radius: radius, castsShadow: false))
        // GlassCard 只画底:滚过的任务卡自己裁进圆角
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .ignoresSafeArea()
    }
}

/// 标题:一行,放不下就截断。排版不会说自己截没截断,拿不受宽度限制的同一行字量一遍来比
private struct TaskPanelTitle: View {
    let text: String
    let onCut: (Bool) -> Void
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0

    var body: some View {
        Text(text).font(DesignTokens.Typography.bodyStrong).lineLimit(1).truncationMode(.tail)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shown = $0 }
            .background(alignment: .leading) {
                Text(text).font(DesignTokens.Typography.bodyStrong).lineLimit(1).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { full = $0 }
                    .hidden()
            }
            .onChange(of: shown > 0 && full > shown + 0.5) { onCut($1) }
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
                    Text("已结束").font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText).padding(.top, 6)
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
                            .font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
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

/// 浮窗:一件任务一扇小窗。标题就是任务说明,里面不再写一遍;标题写不全时才在里面多一行全文
struct TaskFloatingWindow: View {
    let title: String
    let hint: String?
    let settings: TaskPanelSettings
    let feed: ChatFeed
    let taskID: String
    let actions: ChatTaskActions
    let onClose: () -> Void
    /// 刚好装下内容要多高(连标题),变了说一声
    let onFit: (CGFloat) -> Void
    @State private var titleIsCut = false

    var body: some View {
        TaskPanelChrome(title: title, hint: hint, onTitleCut: { titleIsCut = $0 }, settings: settings, onClose: onClose,
                        radius: DesignTokens.Radius.xl) {
            TaskFloatingPanel(feed: feed, taskID: taskID, actions: actions, titleIsCut: titleIsCut) {
                onFit(TaskPanelMetrics.floatingFixedHeight + $0)
            }
        }
    }
}

/// 小窗里标题以下的部分:状态与停止一行钉着不滚,下面直接铺步骤(与任务卡摊开的那一片同一套行),等放行时放行条排在最新一步之下。
/// 停在最新一步,用户自己往上翻、点开某一步时不抢:谁动的由 ChatScrollFollow 认,与对话窗口的消息列表同一套规则
struct TaskFloatingPanel: View {
    @ObservedObject var feed: ChatFeed
    let taskID: String
    let actions: ChatTaskActions
    var titleIsCut = false
    /// 会滚的那一片(步骤)多高,变了说一声
    var onContentHeight: (CGFloat) -> Void = { _ in }
    @State private var scratch = FollowScratch()

    private static var endID: String { "end" }

    var body: some View {
        let entry = feed.tasks[taskID]
        VStack(spacing: TaskPanelMetrics.floatingSpacing) {
            HStack(spacing: 0) {
                StageBadge(stage: entry?.stage)
                Spacer(minLength: 0)
                TaskStopButton(taskID: taskID, entry: entry, stop: actions.stop)
            }
            .frame(height: ActivityMetrics.minHitHeight)
            .padding(.horizontal, TaskPanelMetrics.floatingInset)
            steps(entry)
        }
        .frame(minWidth: 260, minHeight: ActivityMetrics.minHitHeight)
    }

    private func steps(_ entry: ChatFeed.TaskEntry?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: TaskPanelMetrics.floatingSpacing) {
                        TaskCardDetails(taskID: taskID, entry: entry, actions: actions,
                                        showsInstruction: titleIsCut || entry.map(TaskPanelLayout.titleSaysAll) == false,
                                        onStepExpansionChange: stepToggled)
                        // 排在最新一步之下:窗口停在底,放在上面会滚出去看不见
                        if let approvals = actions.approvals {
                            ApprovalBar(taskID: taskID, approvals: approvals, indent: 0)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, TaskPanelMetrics.floatingInset)
                    Color.clear.frame(height: TaskPanelMetrics.bottomInset).id(Self.endID)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset) // 打开时步骤已经放不下的,一开窗就在最新一步
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                switch scratch.follow.geometryChanged(from: old, to: new, now: .now) {
                case .none, .userMoved: break
                case .catchUp, .realign: scrollToEnd(proxy)
                }
            }
        }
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
            .font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }
}

import StatusSurface
import SwiftUI

/// 面板的留白与点击区:这些数值 DESIGN.md 没配令牌,具名放在这里,与任务面板同一套口径(看板也取这里的图标按钮尺寸)
enum TodoPanelMetrics {
    /// 窗口级大卡的留白(DESIGN.md「Layout·卡的留白」):标题行右 20(左边让开系统的关闭键)、顶 12、与内容之间 14
    static let titleInset: CGFloat = 20
    static let titleTopInset: CGFloat = 12
    static let titleToContent: CGFloat = 14
    /// 列表左右 18;底部 12(底 10–12 的上限)
    static let listInset: CGFloat = 18
    static let bottomInset: CGFloat = 12
    /// 图标按钮的点击区(DESIGN.md「图标按钮」:28pt)
    static let iconButtonSize: CGFloat = 28
    /// 行与行之间、行内圈与字之间
    static let rowSpacing: CGFloat = 4
}

/// 面板顶上的三格
enum PanelTab: CaseIterable, Sendable {
    case todo
    case schedule
    case memory

    var label: String {
        switch self {
        case .todo: "待办"
        case .schedule: "定时"
        case .memory: "记忆"
        }
    }
}

/// 待办面板的外框:「待办 / 定时 / 记忆」三格与置顶开关,左上角让给系统的关闭键(CardWindowKeys);玻璃底是全应用同一张方子
/// (DESIGN.md「玻璃怎么画」,窗口级大卡 {rounded.window})。整块背景都能拖动窗口
struct TodoPanelChrome<Content: View>: View {
    @ObservedObject var settings: TodoPanelSettings
    @Binding var tab: PanelTab
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("待办、定时或记忆", selection: $tab) {
                    ForEach(PanelTab.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 8)
                Button { settings.togglePin() } label: {
                    Image(systemName: settings.isPinned ? "pin.fill" : "pin").font(DesignTokens.Typography.iconSm)
                        .frame(width: TodoPanelMetrics.iconButtonSize, height: TodoPanelMetrics.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(settings.isPinned ? Color.primary : SurfaceColors.secondaryText)
                .help(settings.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
                .accessibilityLabel(settings.isPinned ? "取消置顶" : "置顶待办面板")
            }
            .frame(height: TodoPanelMetrics.iconButtonSize)
            .padding(.leading, CardWindowKeys.contentLeading)
            .padding(.trailing, TodoPanelMetrics.titleInset)
            .padding(.top, TodoPanelMetrics.titleTopInset)
            .padding(.bottom, TodoPanelMetrics.titleToContent)
            content
        }
        // 面板是透明窗口、hasShadow = true:阴影由系统跟着卡片轮廓画,这里不自己再画一遍
        .modifier(GlassCard(radius: DesignTokens.Radius.window, castsShadow: false))
        // GlassCard 只画底:滚过的行自己裁进圆角
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.window, style: .continuous))
        .ignoresSafeArea()
    }
}

/// 面板的六种看法(ADR-0065):「看板」排最前、是默认;今天 / 全部 / 已完成是清单,过滤与排序仍走 `TodoQuery`(与 `todo_list` 共用);
/// 象限与复盘是另两种读法。
/// 与工具用的 `TodoQuery.View` 分开:工具那边不添看法
enum TodoPanelLens: CaseIterable, Sendable {
    case board
    case today
    case all
    case matrix
    case review
    case done

    var label: String {
        switch self {
        case .board: "看板"
        case .today: "今天"
        case .all: "全部"
        case .matrix: "象限"
        case .review: "复盘"
        case .done: "已完成"
        }
    }

    /// 清单那三种对应的工具看法;别的不是清单
    var listView: TodoQuery.View? {
        switch self {
        case .board, .matrix, .review: nil
        case .today: .today
        case .all: .all
        case .done: .done
        }
    }
}

/// 面板的内容:「定时」那一格是 `ScheduleTabList`,「记忆」是 `MemoryTab`;「待办」那一格是看法选择器、看板或清单、撤销条(ADR-0056 第 5、7 条;ADR-0065 加看板)
struct TodoPanelRoot: View {
    @ObservedObject var controller: TodoPanelController

    var body: some View {
        TodoPanelChrome(settings: controller.settings, tab: $controller.tab) {
            switch controller.tab {
            case .todo: todos
            case .schedule: if let schedule = controller.schedule { ScheduleTabList(offer: schedule.offer, model: schedule.editing) }
            case .memory: if let memory = controller.memory { MemoryTab(model: memory) }
            }
        }
    }

    private var todos: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Picker("看法", selection: Binding(get: { controller.view }, set: { controller.view = $0 })) {
                    ForEach(TodoPanelLens.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .font(DesignTokens.Typography.label)
                if let tag = controller.tagFilter {
                    Text("只看 #\(tag)").font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
                panelMenu
            }
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.bottom, DesignTokens.Spacing.sm)
            switch controller.view {
            case .board: TodoBoardView(controller: controller)
            case .matrix: TodoMatrixView(controller: controller)
            case .review: TodoReviewView(controller: controller)
            case .today, .all, .done: TodoPanelList(controller: controller)
            }
            if let notice = controller.notice {
                TodoPanelNoticeBar(text: notice) { controller.notice = nil }
            }
            if let removed = controller.lastRemoved {
                TodoPanelUndoBar(removed: removed) { controller.undoRemove() }
            }
        }
        // 撤销条的出入有个动画容器,`.transition(.opacity)` 才真的淡入淡出({motion.state-change})
        .animation(DesignTokens.Motion.stateChange, value: controller.lastRemoved)
        .sheet(item: $controller.sheet) { sheet in
            switch sheet {
            case .item(let id, let draft): TodoItemEditor(controller: controller, id: id, draft: draft)
            case .column(let column): TodoColumnEditor(controller: controller, column: column)
            }
        }
    }

    /// 整个面板的「⋯」:按标签看、导出、导入
    private var panelMenu: some View {
        MoreMenu(label: "待办的更多操作") {
            let tags = TodoTags.inUse(controller.book)
            if !tags.isEmpty {
                Picker("按标签看", selection: $controller.tagFilter) {
                    Text("全部").tag(String?.none)
                    ForEach(tags, id: \.self) { Text("#\($0)").tag(String?.some($0)) }
                }
                .pickerStyle(.menu)
                Divider()
            }
            Button("导出…") { controller.exportTodos() }
            Button("导入…") { controller.importTodos() }
        }
    }
}

/// 清单:一行一条,按看法过滤排序(TodoQuery 与工具共用)
struct TodoPanelList: View {
    @ObservedObject var controller: TodoPanelController

    /// 清单那三种看法之一(看板时这个视图不显示)
    private var listView: TodoQuery.View { controller.view.listView ?? .all }

    var body: some View {
        let items = TodoQuery.items(controller.book, view: listView, now: Date(), calendar: .current).filter(controller.shows)
        VStack(spacing: 0) {
            list(items)
            // 添加的入口在清单末尾,一直显示(DESIGN.md「Interaction」)
            if listView != .done {
                TodoAddButton(title: "添加待办…") { controller.requestAdd() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, TodoPanelMetrics.listInset)
                    .padding(.bottom, TodoPanelMetrics.bottomInset)
            }
        }
    }

    private func list(_ items: [TodoItem]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TodoPanelMetrics.rowSpacing) {
                ForEach(items, id: \.id) { TodoPanelRow(item: $0, controller: controller) }
            }
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.bottom, TodoPanelMetrics.bottomInset)
        }
        .scrollFade()
        .frame(minWidth: 300, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
        .overlay {
            if items.isEmpty {
                EmptyStateCard(icon: emptyIcon, text: emptyText)
                    .padding(.horizontal, TodoPanelMetrics.listInset)
                    .padding(.bottom, TodoPanelMetrics.bottomInset)
            }
        }
    }

    private var emptyIcon: String {
        switch listView {
        case .today: "calendar"
        case .all: "checklist"
        case .done: "checkmark.circle"
        }
    }

    /// 空表说这里会出现什么(DESIGN.md「空与错」)
    private var emptyText: String {
        switch listView {
        case .today: "今天没有到期的待办,也没有标「今天做」的。"
        case .all: "还没有待办。对 Vela 说「记一下,明天买牛奶」就会出现在这里。"
        case .done: "还没有做完的待办。"
        }
    }
}

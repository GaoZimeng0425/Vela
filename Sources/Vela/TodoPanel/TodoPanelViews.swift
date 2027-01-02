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

/// 面板的四种看法(ADR-0065):「看板」排最前、是默认;后三种是清单,过滤与排序仍走 `TodoQuery`(与 `todo_list` 共用)。
/// 与工具用的 `TodoQuery.View` 分开:工具那边不添看法
enum TodoPanelLens: CaseIterable, Sendable {
    case board
    case today
    case all
    case done

    var label: String {
        switch self {
        case .board: "看板"
        case .today: "今天"
        case .all: "全部"
        case .done: "已完成"
        }
    }

    /// 清单那三种对应的工具看法;看板不是清单
    var listView: TodoQuery.View? {
        switch self {
        case .board: nil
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
            Picker("看法", selection: Binding(get: { controller.view }, set: { controller.view = $0 })) {
                ForEach(TodoPanelLens.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .font(DesignTokens.Typography.label)
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.bottom, DesignTokens.Spacing.sm)
            if controller.view == .board {
                TodoBoardView(controller: controller)
            } else {
                TodoPanelList(controller: controller)
            }
            if let removed = controller.lastRemoved {
                TodoPanelUndoBar(removed: removed) { controller.undoRemove() }
            }
        }
        // 撤销条的出入有个动画容器,`.transition(.opacity)` 才真的淡入淡出({motion.state-change})
        .animation(DesignTokens.Motion.stateChange, value: controller.lastRemoved)
    }
}

/// 清单:一行一条,按看法过滤排序(TodoQuery 与工具共用)
struct TodoPanelList: View {
    @ObservedObject var controller: TodoPanelController

    /// 清单那三种看法之一(看板时这个视图不显示)
    private var listView: TodoQuery.View { controller.view.listView ?? .all }

    var body: some View {
        let items = TodoQuery.items(controller.book, view: listView, now: Date(), calendar: .current)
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

/// 一行:圆圈(勾掉 / 重开)、标题(备注悬停看全)、优先级与「今天做」的小标、到期文字、交接状态;行尾「⋯」。
/// 面板不夺焦、没有键盘:改动走鼠标菜单,不点开行内编辑区(ADR-0056 第 5 条;SwiftUI 的 Menu
/// 弹的是鼠标操作的 NSMenu,在不成 key 的面板里照常工作)。看板的卡片也是这一行,标题放到两行(ADR-0065)
struct TodoPanelRow: View {
    let item: TodoItem
    @ObservedObject var controller: TodoPanelController
    /// 标题放几行
    var titleLines = 1
    /// 「移到」能去的那几列;只有看板的卡片给,清单里不出这一项
    var moveTargets: [TodoBoardColumn] = []

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            circleButton
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title).font(DesignTokens.Typography.body).lineLimit(titleLines)
                        .help(item.note?.isEmpty == false ? item.note! : item.title) // 备注悬停看全
                    if let priority = item.priority { chip(priority.label) }
                    if item.doToday { chip("今天做") }
                    Spacer(minLength: 4)
                }
                if let due = dueText {
                    Text(due).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
                if let status = controller.handoffStatus(of: item) {
                    Text(status).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                        .lineLimit(1)
                }
            }
            moreMenu
        }
        .padding(.vertical, 2)
    }

    /// 圆圈:系统图标的两个状态,不自己画;点一下勾掉、再点重开(第 5 条)
    private var circleButton: some View {
        Button { controller.toggleDone(item.id) } label: {
            Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                .font(DesignTokens.Typography.iconMd)
                .frame(width: TodoPanelMetrics.iconButtonSize, height: TodoPanelMetrics.iconButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(CapsuleButtonStyle())
        .foregroundStyle(item.isDone ? SurfaceColors.green : SurfaceColors.secondaryText)
        .help(item.isDone ? "重开" : "勾掉")
        .accessibilityLabel(item.isDone ? "重开 \(item.number)" : "勾掉 \(item.number)")
    }

    /// 小标:一粒胶囊,字是主色,底是填充(DESIGN.md 的 chip)
    private func chip(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.Typography.label)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(SurfaceColors.fillHover))
            .foregroundStyle(SurfaceColors.text)
            .lineLimit(1)
            .fixedSize()
    }

    /// 到期文字与 `todo_list` 同一个口径:过期了写「已过期」,带时刻的带 HH:mm
    private var dueText: String? {
        guard let due = item.due else { return nil }
        let calendar = Calendar.current
        if TodoTools.overdue(item, now: Date(), calendar: calendar) { return "已过期" }
        return TodoDue.describe(due, hasTime: item.dueHasTime, now: Date(), calendar: calendar) + "到期"
    }

    // MARK: - 「⋯」菜单

    private var moreMenu: some View {
        MoreMenu(label: "\(item.number) 的更多操作") {
            if !moveTargets.isEmpty { columnPicker }
            priorityPicker
            Toggle("今天做", isOn: Binding(get: { item.doToday }, set: { controller.setDoToday(item.id, $0) }))
            dueMenu
            Divider()
            handoffItem
            Divider()
            Button("删除", role: .destructive) { controller.remove(item.id) }
        }
    }

    /// 移到哪一列,结果同拖过去(拖进「已完成」= 勾掉);现在所在的那一列打勾
    private var columnPicker: some View {
        let current = item.isDone ? moveTargets.first(where: \.isDone)?.id : controller.book.column(of: item).map { "col-\($0.id)" }
        return Picker("移到", selection: Binding(get: { current }, set: { id in
            guard let column = moveTargets.first(where: { $0.id == id }) else { return }
            controller.move(item.id, to: column)
        })) {
            ForEach(moveTargets) { column in
                if column.isDone { Divider() }
                Text(column.name).tag(Optional(column.id))
            }
        }
        .pickerStyle(.menu)
    }

    /// 优先级:高 / 中 / 低 / 清除,现在选的打勾
    private var priorityPicker: some View {
        Picker("优先级", selection: Binding(get: { item.priority }, set: { controller.setPriority(item.id, $0) })) {
            Text("高").tag(Optional(TodoPriority.high))
            Text("中").tag(Optional(TodoPriority.medium))
            Text("低").tag(Optional(TodoPriority.low))
            Divider()
            Text("清除").tag(Optional<TodoPriority>.none)
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    /// 到期日:今天 / 明天 / 后天 / 下周一…周日 / 挑日期…(面板自己弹一扇不夺焦的小面板)/ 清除
    private var dueMenu: some View {
        Menu {
            ForEach([0, 1, 2], id: \.self) { offset in
                Button(dayName(offset)) { controller.setDueDate(item.id, day(offset)) }
            }
            Divider()
            ForEach(0..<7, id: \.self) { weekday in
                Button("下\(Self.weekdayNames[weekday])") { controller.setDueDate(item.id, nextWeekday(weekday)) }
            }
            Divider()
            Button("挑日期…") { controller.openDatePicker(for: item.id) }
            if item.due != nil {
                Button("清除到期") { controller.setDueDate(item.id, nil) }
            }
        } label: {
            Label("到期日", systemImage: "calendar")
        }
    }

    /// 「交给 Vela」:开着交接显示「已交给 Vela」并变灰(第 12 条);点一下把那句固定话发进对话(第 8 条)
    @ViewBuilder private var handoffItem: some View {
        if controller.isHandingOff(item) {
            Button("已交给 Vela") {}
                .disabled(true)
        } else {
            Button("交给 Vela") { controller.handOff(item.id) }
        }
    }

    // MARK: - 日子(由程序算,不让用户挑数字)

    private static let weekdayNames = ["一", "二", "三", "四", "五", "六", "日"]

    private func day(_ offset: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: offset, to: Calendar.current.startOfDay(for: Date()))!
    }

    /// 「今天 / 明天 / 后天」菜单项上写的字
    private func dayName(_ offset: Int) -> String {
        ["今天", "明天", "后天"][offset]
    }

    /// 下周几:下个周一(今天就是周一则 +7)再数过去,与 `TodoDue` 的「下周X」同一个算法
    private func nextWeekday(_ offset: Int) -> Date {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let toMonday = (2 - calendar.component(.weekday, from: today) + 7) % 7
        let monday = calendar.date(byAdding: .day, value: toMonday == 0 ? 7 : toMonday, to: today)!
        return calendar.date(byAdding: .day, value: offset, to: monday)!
    }
}

/// 撤销条:「已删掉 t5 买牛奶 · 撤销」。只显示最近一次删除,新删除替换,面板关掉即清(第 7 条)
struct TodoPanelUndoBar: View {
    let removed: TodoItem
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("已删掉 \(removed.number) \(removed.title)")
                .font(DesignTokens.Typography.label)
                .foregroundStyle(SurfaceColors.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("撤销") { undo() }
                .font(DesignTokens.Typography.label)
                .buttonStyle(CapsuleButtonStyle())
                .help("把这条放回原处,编号不变")
                .accessibilityLabel("撤销删除 \(removed.number)")
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(SurfaceColors.fill))
        .padding(.horizontal, TodoPanelMetrics.listInset)
        .padding(.bottom, TodoPanelMetrics.bottomInset)
        .transition(.opacity)
    }
}

/// 「挑日期」小面板的内容:graphical DatePicker + 清除;第 2 层浮层(浮在待办面板的玻璃上,DESIGN.md「Elevation & Depth」)
struct TodoDatePickerPanelContent: View {
    @State private var draft: Date
    /// 面板本体:选了日子 / 清除从这转给控制器接的回调
    let panel: TodoDatePickerPanel

    init(initial: Date, panel: TodoDatePickerPanel) {
        _draft = State(initialValue: initial)
        self.panel = panel
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            DatePicker("到期日", selection: $draft, displayedComponents: [.date])
                .datePickerStyle(.graphical)
                .labelsHidden()
                .onChange(of: draft) { _, new in panel.onPick?(new) }
            Button("清除到期") { panel.onClear?() }
                .font(DesignTokens.Typography.label)
        }
        .padding(DesignTokens.Spacing.md)
        .modifier(RaisedGlassCard())
    }
}

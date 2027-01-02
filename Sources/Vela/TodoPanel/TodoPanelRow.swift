import StatusSurface
import SwiftUI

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
                    if let repeats = item.repeats { chip(repeats.unit.label) }
                    ForEach(item.tags ?? [], id: \.self) { chip("#\($0)") }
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
            Button("编辑…") { controller.requestEdit(item.id) }
            if !moveTargets.isEmpty {
                columnPicker
                if !item.isDone { orderMenu }
            }
            priorityPicker
            Toggle("今天做", isOn: Binding(get: { item.doToday }, set: { controller.setDoToday(item.id, $0) }))
            if !item.isDone { repeatPicker }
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

    /// 列内手动排序(拖卡之外看得见的入口);点了这一列就改成手动排序
    private var orderMenu: some View {
        Menu("顺序") {
            Button("移到最前") { controller.nudge(item.id, by: -Int(Int16.max)) }
            Button("上移") { controller.nudge(item.id, by: -1) }
            Button("下移") { controller.nudge(item.id, by: 1) }
        }
    }

    private var repeatPicker: some View {
        Picker("重复", selection: Binding(get: { item.repeats?.unit }, set: { controller.setRepeat(item.id, $0) })) {
            Text("不重复").tag(TodoRepeat.Unit?.none)
            ForEach(TodoRepeat.Unit.allCases, id: \.self) { Text($0.label).tag(TodoRepeat.Unit?.some($0)) }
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

/// 导入导出做完的那一句,点掉就没
struct TodoPanelNoticeBar: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(text).font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
            Spacer(minLength: 8)
            Button("收起", action: dismiss).font(DesignTokens.Typography.label).buttonStyle(CapsuleButtonStyle())
                .accessibilityLabel("收起这句提示")
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(SurfaceColors.fill))
        .padding(.horizontal, TodoPanelMetrics.listInset)
        .padding(.bottom, TodoPanelMetrics.bottomInset)
    }
}

/// 清单与列末尾那一粒「添加…」(与「定时」那一格同一个样子)
struct TodoAddButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(DesignTokens.Typography.label)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(height: TodoPanelMetrics.iconButtonSize)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fill))
        .foregroundStyle(SurfaceColors.text)
    }
}

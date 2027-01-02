import StatusSurface
import SwiftUI

/// 添加或编辑一条待办(面板自己不成 key,这张表单成,打开时 Vela 到前台)
struct TodoItemEditor: View {
    @ObservedObject var controller: TodoPanelController
    let id: Int?
    /// 打开时填的内容:保存只写和它不同的格子
    private let opened: TodoDraft
    @State private var draft: TodoDraft
    /// 上一次没存成的原因
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(controller: TodoPanelController, id: Int?, draft: TodoDraft) {
        self.controller = controller
        self.id = id
        opened = draft
        _draft = State(initialValue: draft)
    }

    private var problems: [String] { draft.problems(now: Date(), calendar: .current) }

    var body: some View {
        EditorFrame(title: id == nil ? "添加待办" : "编辑待办", isSaving: false, problems: problems,
                    cancel: { dismiss() }, save: { failure = controller.save(draft, id: id, opened: opened) },
                    confirmTitle: id == nil ? "添加" : "保存", failure: failure) {
            TextField("标题", text: $draft.title, prompt: Text("要办的事"))
            LongField(name: "备注", text: $draft.note, lines: 1...4, hint: "数量、地点、给谁;可以不填。")
            Hinted(hint: "今天、明天 18:30、下周一、1月10日、2027-01-05;留空是不设。") {
                TextField("到期", text: $draft.due, prompt: Text("不设"))
            }
            Picker("提前提醒", selection: $draft.remindBefore) {
                Text("不提前").tag(Int?.none)
                ForEach(remindChoices, id: \.self) { Text(TodoReminderPlanner.span($0)).tag(Int?.some($0)) }
            }
            .disabled(draft.due.trimmingCharacters(in: .whitespaces).isEmpty)
            Hinted(hint: "几个用空格分开。") {
                TextField("标签", text: $draft.tags, prompt: Text("工作 报销"))
            }
            Picker("优先级", selection: $draft.priority) {
                Text("不设").tag(TodoPriority?.none)
                ForEach(TodoPriority.allCases, id: \.self) { Text($0.label).tag(TodoPriority?.some($0)) }
            }
            Picker("重复", selection: $draft.repeats) {
                Text("不重复").tag(TodoRepeat.Unit?.none)
                ForEach(TodoRepeat.Unit.allCases, id: \.self) { Text($0.label).tag(TodoRepeat.Unit?.some($0)) }
            }
            Picker("列", selection: columnSelection) {
                ForEach(controller.book.columns) { Text($0.name).tag($0.id) }
            }
            Toggle("今天做", isOn: $draft.doToday)
        }
        .frame(width: 420, height: 520)
    }

    /// 常用的几档;对话里定的别的分钟数也列出来,免得一打开就丢
    private var remindChoices: [Int] {
        Set([5, 15, 30, 60, 120, 1440] + [draft.remindBefore].compactMap(\.self)).sorted()
    }

    /// 没填列、或指到已删的列,选中第一列(与看板同一个算法)
    private var columnSelection: Binding<String> {
        Binding(get: {
            let columns = controller.book.columns
            return columns.first { $0.id == draft.columnID }?.id ?? columns.first?.id ?? ""
        }, set: { draft.columnID = $0 })
    }
}

/// 添加一列,或给一列改名
struct TodoColumnEditor: View {
    @ObservedObject var controller: TodoPanelController
    let column: TodoColumn?
    @State private var name: String
    @Environment(\.dismiss) private var dismiss

    init(controller: TodoPanelController, column: TodoColumn?) {
        self.controller = controller
        self.column = column
        _name = State(initialValue: column?.name ?? "")
    }

    private var problems: [String] {
        [controller.book.columnNameProblem(name, renaming: column?.id)].compactMap(\.self)
    }

    var body: some View {
        EditorFrame(title: column == nil ? "添加一列" : "改名", isSaving: false, problems: problems,
                    cancel: { dismiss() }, save: { controller.saveColumn(name, renaming: column) },
                    confirmTitle: column == nil ? "添加" : "保存") {
            TextField("名字", text: $name)
        }
        .frame(width: 320, height: 220)
    }
}

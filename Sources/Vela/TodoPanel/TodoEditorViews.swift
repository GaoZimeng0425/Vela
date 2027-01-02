import StatusSurface
import SwiftUI

/// 添加或编辑一条待办(面板自己不成 key,这张表单成,打开时 Vela 到前台)
struct TodoItemEditor: View {
    @ObservedObject var controller: TodoPanelController
    let id: Int?
    @State var draft: TodoDraft
    @Environment(\.dismiss) private var dismiss

    private var problems: [String] { draft.problems(now: Date(), calendar: .current) }

    var body: some View {
        EditorFrame(title: id == nil ? "添加待办" : "编辑待办", isSaving: false, problems: problems,
                    cancel: { dismiss() }, save: { controller.save(draft, id: id) }, confirmTitle: id == nil ? "添加" : "保存") {
            TextField("标题", text: $draft.title, prompt: Text("要办的事"))
            LongField(name: "备注", text: $draft.note, lines: 1...4, hint: "数量、地点、给谁;可以不填。")
            Hinted(hint: "今天、明天 18:30、下周一、1月10日、2027-01-05;留空是不设。") {
                TextField("到期", text: $draft.due, prompt: Text("不设"))
            }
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

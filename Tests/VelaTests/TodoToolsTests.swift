import AgentCore
import Foundation
import Session
import Testing
@testable import Vela

/// 四个待办工具(ADR-0052):结果文案、改各字段与勾掉 / 重开、删带原文与恢复办法、来源判定、请求尾部
@Suite("TodoTools", .timeLimit(.minutes(5)))
struct TodoToolsTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    /// 2026-12-29(周二)16:00,东八区
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 16))!
    }

    private func tools(_ store: TodoStoring = InMemoryTodoStore(),
                       said: Bool = true,
                       now: @escaping @Sendable () -> Date = { Date() }) -> TodoTools {
        let inputs: @MainActor @Sendable () -> [TurnUserInput]
        if said {
            inputs = { [TurnUserInput(ledgerSeq: 1, inputID: "i1", said: "记一下")] }
        } else {
            inputs = { [] }
        }
        return TodoTools(store: store, userInputs: inputs, now: now, calendar: calendar)
    }

    private func call(_ name: String, _ args: [String: String], bools: [String: Bool] = [:], numbers: [String: Double] = [:]) -> ToolCall {
        var arguments: [String: JSONValue] = args.mapValues { .string($0) }
        for (key, value) in bools { arguments[key] = .bool(value) }
        for (key, value) in numbers { arguments[key] = .number(value) }
        return ToolCall(id: "c1", name: name, arguments: .object(arguments))
    }

    private func run(_ tool: TodoTools, _ name: String, _ args: [String: String], bools: [String: Bool] = [:],
                     numbers: [String: Double] = [:]) async -> ToolResult {
        (try? await tool.execute(call(name, args, bools: bools, numbers: numbers))) ?? .failure("抛错了")
    }

    @Test("todo_add:结果是人话,编号 t1 起;到期由程序算")
    func addResult() async {
        let tool = tools(now: { self.now })
        let result = await run(tool, MainAgentToolName.todoAdd, ["title": "买牛奶", "due": "明天"])
        #expect(result.ok)
        #expect(result.detail == "已记下 1 条待办:t1 买牛奶,明天到期")
        let again = await run(tool, MainAgentToolName.todoAdd, ["title": "交房租", "priority": "高", "due": "2027-01-05 09:00"], bools: ["do_today": true])
        #expect(again.detail == "已记下 1 条待办:t2 交房租,2027年1月5日 09:00到期,已标「今天做」")
        let store = tool.store
        #expect(store.read().items.count == 2)
        #expect(store.read().items[1].priority == .high)
        #expect(store.read().items[1].due == calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 9)))
    }

    @Test("标签与重复:记时带上;按标签列;勾掉带重复的说明下一次记成哪条")
    func tagsAndRepeat() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "交周报", "due": "明天", "tags": "#工作,周", "repeat": "每周"])
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "买牛奶"])
        let tagged = await run(tool, MainAgentToolName.todoList, ["tag": "工作"])
        #expect(tagged.detail.contains("#工作 #周 | 每周重复") && !tagged.detail.contains("买牛奶"))
        let done = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], bools: ["done": true])
        #expect(done.detail.contains("下一次记成 t3,2027年1月6日到期"))
        #expect(!(await run(tool, MainAgentToolName.todoUpdate, ["id": "t3", "repeat": "偶尔"]).ok))
        _ = await run(tool, MainAgentToolName.todoUpdate, ["id": "t3", "repeat": "不重复", "tags": "无"])
        #expect(store.read().items.last?.repeats == nil && store.read().items.last?.tags == nil)
    }

    @Test("remind_before:要有到期、要是整数分钟;改成 0 是不提前了")
    func remindBefore() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        let noDue = await run(tool, MainAgentToolName.todoAdd, ["title": "交房租"], numbers: ["remind_before": 10])
        #expect(!noDue.ok && store.read().items.isEmpty)
        let added = await run(tool, MainAgentToolName.todoAdd, ["title": "开会", "due": "明天 10:00"], numbers: ["remind_before": 15])
        #expect(added.detail == "已记下 1 条待办:t1 开会,明天 10:00到期,提前 15 分钟提醒")
        let negative = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], numbers: ["remind_before": -5])
        #expect(!negative.ok && store.read().items.first?.remindBefore == 15)
        let cleared = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], numbers: ["remind_before": 0])
        #expect(cleared.ok && store.read().items.first?.remindBefore == nil)
    }

    @Test("到期认不出:原样回给模型并说明认法")
    func unrecognizedDue() async {
        let result = await run(tools(), MainAgentToolName.todoAdd, ["title": "买牛奶", "due": "下辈子"])
        #expect(!result.ok)
        #expect(result.detail.contains("下辈子"))
        #expect(result.detail.contains("认不出"))
    }

    @Test("todo_list 三种看法;行带编号、标题、优先级、到期、今天做、状态")
    func listViews() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "买牛奶", "due": "明天"])
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "交房租", "priority": "高", "due": "2026-12-28"])
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "理桌面"])
        _ = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], bools: ["done": true])

        let all = await run(tool, MainAgentToolName.todoList, [:])
        #expect(all.detail.contains("待办 2 条:"))
        #expect(all.detail.contains("t3 理桌面"))

        let today = await run(tool, MainAgentToolName.todoList, ["view": "今天"])
        #expect(today.detail.contains("t2 交房租")) // 已过期的也在「今天」
        #expect(!today.detail.contains("理桌面"))
        #expect(!today.detail.contains("买牛奶")) // 勾掉的不进「今天」

        let done = await run(tool, MainAgentToolName.todoList, ["view": "已完成"])
        #expect(done.detail.contains("t1 买牛奶 | 列:收件箱 | 明天到期 | 已完成")) // 每行带着它在看板的哪一列(ADR-0065)
        let bad = await run(tool, MainAgentToolName.todoList, ["view": "将来"])
        #expect(!bad.ok)
    }

    @Test("todo_columns:加、改名、删;重名与没有这列回绝;只剩一列删不得;todo_add / todo_update 的 column 认列名(ADR-0065)")
    func boardColumns() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        // 加:已经有一列叫这个的不加
        #expect(await run(tool, MainAgentToolName.todoColumns, ["action": "add", "name": "等待"]).detail.contains("已加一列「等待」"))
        let duplicate = await run(tool, MainAgentToolName.todoColumns, ["action": "add", "name": "进行中"])
        #expect(!duplicate.ok && duplicate.detail.contains("现在的列:「收件箱」、「进行中」、「等待」"))
        // 改名:没有这列回绝;与别的列重名不改
        let missing = await run(tool, MainAgentToolName.todoColumns, ["action": "rename", "column": "没有的", "name": "新名"])
        #expect(!missing.ok && missing.detail.contains("没有叫「没有的」的列"))
        let clash = await run(tool, MainAgentToolName.todoColumns, ["action": "rename", "column": "等待", "name": "进行中"])
        #expect(!clash.ok)
        let renamed = await run(tool, MainAgentToolName.todoColumns, ["action": "rename", "column": "等待", "name": "等人回"])
        #expect(renamed.detail.contains("已把「等待」改名为「等人回」"))
        // 记一条放进「等人回」;没有这列回绝、不记
        let added = await run(tool, MainAgentToolName.todoAdd, ["title": "回电话", "column": "等人回"])
        #expect(added.detail.contains("在「等人回」列"))
        #expect(!(await run(tool, MainAgentToolName.todoAdd, ["title": "不该记", "column": "没有的"]).ok))
        #expect(store.read().items.count == 1)
        #expect(store.read().items.first.flatMap(store.read().column(of:))?.name == "等人回")
        // 挪:todo_update 的 column;清单每行带列
        let moved = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1", "column": "进行中"])
        #expect(moved.detail.contains("挪到「进行中」列"))
        #expect((await run(tool, MainAgentToolName.todoList, [:])).detail.contains("t1 回电话 | 列:进行中"))
        #expect(!(await run(tool, MainAgentToolName.todoUpdate, ["id": "t1", "column": "没有的"]).ok))
        // 删列:里面的待办挪到第一列;只剩一列删不得
        _ = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1", "column": "等人回"])
        let removed = await run(tool, MainAgentToolName.todoColumns, ["action": "remove", "column": "等人回"])
        #expect(removed.detail.contains("已删掉列「等人回」,里面 1 条待办挪到了「收件箱」"))
        #expect(store.read().items.first.flatMap(store.read().column(of:))?.name == "收件箱")
        _ = await run(tool, MainAgentToolName.todoColumns, ["action": "remove", "column": "进行中"])
        let last = await run(tool, MainAgentToolName.todoColumns, ["action": "remove", "column": "收件箱"])
        #expect(!last.ok && last.detail.contains("只剩这一列"))
        // 来源判定与参数:这一轮没有用户的话,回绝;action 认不出回绝
        let silent = tools(store, said: false)
        #expect(!(await run(silent, MainAgentToolName.todoColumns, ["action": "add", "name": "偷加"]).ok))
        #expect((await run(tool, MainAgentToolName.todoColumns, ["action": "dance"])).detail.contains("action 要是"))
    }

    @Test("todo_update:改各字段;done 勾掉与重开;没有这条报「没有待办」")
    func updateFields() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "买牛奶", "due": "明天", "priority": "低"])

        let changed = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1", "title": "买两盒牛奶", "due": "周五 18:30", "priority": "中"])
        #expect(changed.detail.contains("已改 t1 买两盒牛奶"))
        #expect(changed.detail.contains("到期"))
        let item = store.read().items[0]
        #expect(item.priority == .medium)
        #expect(item.due == calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 18, minute: 30)))
        #expect(item.dueHasTime)

        #expect(await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], bools: ["done": true]).detail.contains("已勾掉:t1"))
        #expect(store.read().items[0].isDone)
        #expect(await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], bools: ["done": false]).detail.contains("已重开:t1"))
        #expect(!store.read().items[0].isDone)

        let missing = await run(tool, MainAgentToolName.todoUpdate, ["id": "t9", "title": "无所谓"])
        #expect(missing.detail.contains("没有待办 t9"))
        let nothing = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"])
        #expect(nothing.detail.contains("没有要改的"))
    }

    @Test("todo_remove:结果带原文与恢复办法;账里进「删掉的」")
    func removeResult() async {
        let store = InMemoryTodoStore()
        let tool = tools(store, now: { self.now })
        _ = await run(tool, MainAgentToolName.todoAdd, ["title": "买牛奶", "note": "两盒", "priority": "高", "due": "明天"])

        let removed = await run(tool, MainAgentToolName.todoRemove, ["id": "t1"])
        #expect(removed.detail.contains("已删掉 1 条待办:t1 买牛奶"))
        #expect(removed.detail.contains("备注:两盒"))
        #expect(removed.detail.contains("优先级 高"))
        #expect(removed.detail.contains("明天到期"))
        #expect(removed.detail.contains("要恢复就用 todo_add 原样再加"))
        #expect(store.read().items.isEmpty)
        #expect(store.read().deleted.first?.item.title == "买牛奶")

        let again = await run(tool, MainAgentToolName.todoRemove, ["id": "t1"])
        #expect(!again.ok)
        let newID = await run(tool, MainAgentToolName.todoAdd, ["title": "别的"])
        #expect(newID.detail.contains("t2")) // 删掉的号不复用
    }

    @Test("来源判定:这一轮没有用户的话,记、改、删回绝;列放行")
    func sourceGate() async {
        let store = InMemoryTodoStore()
        _ = try? store.modify { $0.items.append(TodoItem(id: 1, title: "已有的", note: nil, priority: nil, due: nil, dueHasTime: false,
                                                         createdAt: Date(timeIntervalSince1970: 1), completedAt: nil, doToday: false)) }
        let tool = tools(store, said: false)
        let refusedAdd = await run(tool, MainAgentToolName.todoAdd, ["title": "插件要记的"])
        #expect(refusedAdd.detail.contains("这一轮没有你亲自说的话"))
        let refusedUpdate = await run(tool, MainAgentToolName.todoUpdate, ["id": "t1"], bools: ["done": true])
        #expect(refusedUpdate.detail.contains("这一轮没有你亲自说的话"))
        let refusedRemove = await run(tool, MainAgentToolName.todoRemove, ["id": "t1"])
        #expect(refusedRemove.detail.contains("这一轮没有你亲自说的话"))
        #expect(store.read().items.count == 1) // 都没动账
        let listed = await run(tool, MainAgentToolName.todoList, [:])
        #expect(listed.ok)
    }

    @Test("编号「t3」「3」都认;写不出号报缺参")
    func itemIDFormats() async {
        #expect(TodoTools.itemID("t3") == 3)
        #expect(TodoTools.itemID("3") == 3)
        #expect(TodoTools.itemID("牛奶") == nil)
        #expect(TodoTools.itemID(nil) == nil)
        let result = await run(tools(), MainAgentToolName.todoRemove, [:])
        #expect(result.detail.contains("缺 id"))
    }

    @Test("请求尾部 <vela:todos>:今天到期与已过期的列出来,过期的排最前;没有就不带;做完的不列")
    func tailContext() async {
        let store = InMemoryTodoStore()
        let future = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 29))!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28))!
        _ = try? store.modify {
            $0.items.append(TodoItem(id: 1, title: "过期 <重要的>", note: nil, priority: nil, due: yesterday, dueHasTime: false,
                                     createdAt: now, completedAt: nil, doToday: false))
            $0.items.append(TodoItem(id: 2, title: "今天到期", note: nil, priority: nil, due: today, dueHasTime: false,
                                     createdAt: now, completedAt: nil, doToday: false))
            $0.items.append(TodoItem(id: 3, title: "将来的", note: nil, priority: nil, due: future, dueHasTime: false,
                                     createdAt: now, completedAt: nil, doToday: false))
            $0.items.append(TodoItem(id: 4, title: "做完的", note: nil, priority: nil, due: today, dueHasTime: false,
                                     createdAt: now, completedAt: now, doToday: false))
            $0.items.append(TodoItem(id: 5, title: "没到期只标今天做", note: nil, priority: nil, due: nil, dueHasTime: false,
                                     createdAt: now, completedAt: nil, doToday: true))
        }
        let tail = TodoTailContext(store: store, now: { self.now }, calendar: calendar)
        let rendered = await tail.render()
        let lines = rendered.components(separatedBy: "\n")
        #expect(lines.first == "<vela:todos>")
        #expect(lines.last == "</vela:todos>")
        #expect(lines.count == 4)
        #expect(lines[1] == "t1 过期 重要的 已过期") // 尖括号不进状态块,过期的排最前
        #expect(lines[2] == "t2 今天到期 今天")

        let empty = TodoTailContext(store: InMemoryTodoStore(), now: { self.now }, calendar: calendar)
        #expect(await empty.render() == "")
    }

    @Test("请求尾部最多 10 行;同一天到期的按编号排,顺序稳定")
    func tailLimit() async {
        let store = InMemoryTodoStore()
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 29))!
        _ = try? store.modify {
            for id in 1...14 {
                $0.items.append(TodoItem(id: id, title: "第\(id)件", note: nil, priority: nil, due: today, dueHasTime: false,
                                         createdAt: now, completedAt: nil, doToday: false))
            }
        }
        let tail = TodoTailContext(store: store, now: { self.now }, calendar: calendar)
        let lines = await tail.render().components(separatedBy: "\n")
        #expect(lines.count == 12) // 首尾两行 + 10 条
        // 14 条同一天到期:留下编号最小的 10 条,且按编号排(排序不平局决胜的话顺序不定)
        for (index, line) in lines.dropFirst().dropLast().enumerated() {
            #expect(line == "t\(index + 1) 第\(index + 1)件 今天")
        }
    }
}

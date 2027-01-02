import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 面板里打字、重复、列内排序、导入导出用到的账上函数,与旧账的读法
@Suite("TodoPanelEditing", .timeLimit(.minutes(5)))
struct TodoPanelEditingTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private func day(_ month: Int, _ day: Int, year: Int = 2027) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func item(_ id: Int, _ title: String = "事", due: Date? = nil, created: Double = 100) -> TodoItem {
        TodoItem(id: id, title: title, note: nil, priority: nil, due: due, dueHasTime: false,
                 createdAt: Date(timeIntervalSince1970: created), completedAt: nil, doToday: false)
    }

    private func book(_ items: [TodoItem]) -> TodoBook {
        var book = TodoBook()
        book.items = items
        book.nextID = (items.map(\.id).max() ?? 0) + 1
        return book
    }

    @Test("第 2 版的账(没有标签、重复、名次、排序)照读,字段不丢")
    func readsPreviousVersion() throws {
        let json = """
        {"version":2,"nextID":2,"deleted":[],"columns":[{"id":"a","name":"收件箱"}],
         "items":[{"id":1,"title":"买牛奶","note":"两盒","priority":"high","due":"2027-01-05T00:00:00Z","dueHasTime":false,"remindBefore":15,
                   "createdAt":"2027-01-01T00:00:00Z","doToday":true,"columnID":"a",
                   "handoff":{"taskID":"t-1","dispatchedAt":"2027-01-02T00:00:00Z"}}]}
        """
        let url = TestTempRoot.url.appendingPathComponent("todos-v2-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        let read = TodoFileStore(url: url).read()
        let first = try #require(read.items.first)
        #expect(read.version == TodoBook.currentVersion)
        #expect(first.note == "两盒" && first.priority == .high && first.doToday && first.columnID == "a")
        #expect(first.handoff?.taskID == "t-1" && first.remindBefore == 15)
        #expect(first.tags == nil && first.repeats == nil && read.columns.first?.sort == nil)
    }

    @Test("带重复的勾掉记下一条;重开把没动过的下一条收回,再勾仍只有一条")
    func repeatCompletes() {
        var source = item(1, "交周报", due: day(1, 4))
        source.repeats = TodoRepeat(.week)
        source.tags = ["工作"]
        source.remindBefore = 15
        var book = book([source])
        book.complete(1, at: day(1, 4), calendar: calendar)
        book.complete(1, at: day(1, 4), calendar: calendar)
        #expect(book.items.map(\.id) == [1, 2])
        #expect(book.items[1].due == day(1, 11) && book.items[1].tags == ["工作"] && book.items[1].repeats?.unit == .week && book.items[1].remindBefore == 15)
        book.reopen(1)
        #expect(book.items.map(\.id) == [1] && book.items[0].repeats?.unit == .week && !book.items[0].isDone)
        book.complete(1, at: day(1, 4), calendar: calendar)
        #expect(book.items.filter { !$0.isDone }.count == 1)
    }

    @Test("重开时下一条改过到期、今天做、列或重复,就留着不删")
    func reopenKeepsEditedFollowUp() {
        let changes: [(inout TodoItem) -> Void] = [
            { $0.due = $0.due?.addingTimeInterval(86400) }, { $0.doToday = true },
            { $0.columnID = "别的" }, { $0.repeats = TodoRepeat(.day) },
        ]
        for change in changes {
            var source = item(1, due: day(1, 4))
            source.repeats = TodoRepeat(.week)
            var book = book([source])
            book.complete(1, at: day(1, 4), calendar: calendar)
            change(&book.items[1])
            book.reopen(1, calendar: calendar)
            #expect(book.items.count == 2)
        }
    }

    @Test("下一次落在勾掉那天之后;工作日跳周末;每月 31 号过了 2 月还是 31 号")
    func repeatDates() {
        #expect(TodoRepeat(.day).next(after: day(1, 1), completedAt: day(1, 6), calendar: calendar) == day(1, 7))
        // 2027-01-08 是周五
        #expect(TodoRepeat(.weekday).next(after: day(1, 8), completedAt: day(1, 8), calendar: calendar) == day(1, 11))
        let monthly = TodoRepeat(.month).anchored(to: day(1, 31), calendar: calendar)
        let february = monthly.next(after: day(1, 31), completedAt: day(1, 31), calendar: calendar)
        #expect(february == day(2, 28))
        #expect(monthly.next(after: february, completedAt: february, calendar: calendar) == day(3, 31))
    }

    @Test("拖到某张卡前面:这一列改成手动排序;换回按到期就按到期")
    func manualOrder() throws {
        var book = book([item(1, due: day(1, 1)), item(2, due: day(1, 2)), item(3, due: day(1, 3))])
        let column = try #require(book.columns.first)
        book.place(3, column: column.id, before: 1, now: day(1, 1), calendar: calendar)
        var inbox = try #require(book.columns.first)
        #expect(inbox.sort == .manual)
        #expect(book.openItems(in: inbox, now: day(1, 1), calendar: calendar).map(\.id) == [3, 1, 2])
        book.setSort(.due, column: inbox.id, now: day(1, 1), calendar: calendar)
        inbox = try #require(book.columns.first)
        #expect(book.openItems(in: inbox, now: day(1, 1), calendar: calendar).map(\.id) == [1, 2, 3])
    }

    @Test("表单:添加一条带标签与到期;编辑时没动到期那一格,到期与时刻原样")
    func draft() throws {
        var book = book([])
        var draft = TodoDraft(tag: "家")
        draft.title = " 买牛奶 "
        draft.due = "明天"
        draft.add(to: &book, now: day(1, 1), calendar: calendar)
        let added = try #require(book.items.first)
        #expect(added.title == "买牛奶" && added.due == day(1, 2) && added.tags == ["家"] && book.nextID == 2)
        book.items[0].due = day(1, 2).addingTimeInterval(9 * 3600 + 30)
        book.items[0].dueHasTime = true
        let opened = TodoDraft(item: book.items[0], calendar: calendar)
        var edit = opened
        edit.title = "买两盒"
        book.items[0].priority = .high // 表单开着的时候在对话里改的
        edit.apply(to: &book, id: 1, opened: opened, now: day(1, 9), calendar: calendar)
        #expect(book.items[0].title == "买两盒" && book.items[0].priority == .high)
        #expect(book.items[0].due == day(1, 2).addingTimeInterval(9 * 3600 + 30))
        edit.due = "大概哪天"
        #expect(!edit.problems(now: day(1, 9), calendar: calendar).isEmpty)
    }

    @Test("导出再导入:新账里条目与列都在、交接不带;再导一次不翻倍;不是待办文件的回绝")
    func exchange() throws {
        var source = book([item(1, "甲"), item(2, "乙", created: 200)])
        source.addColumn(named: "等待")
        source.items[1].columnID = source.columns[2].id
        source.items[1].tags = ["工作"]
        source.items[1].repeats = TodoRepeat(.month, monthDay: 99)
        source.items[1].handoff = TodoHandoff(taskID: "t-9", dispatchedAt: Date(timeIntervalSince1970: 300))
        let data = try TodoExchange.export(source)
        var target = book([item(7, "本来就有")])
        TodoExchange.merge(try TodoExchange.parse(data), into: &target)
        TodoExchange.merge(try TodoExchange.parse(data), into: &target)
        #expect(target.items.map(\.title) == ["本来就有", "甲", "乙"])
        #expect(target.items.map(\.id) == [7, 8, 9])
        let moved = try #require(target.items.last)
        #expect(target.column(of: moved)?.name == "等待" && moved.tags == ["工作"] && moved.handoff == nil && moved.repeats?.monthDay == 31)
        #expect(throws: TodoExchange.Failure.unreadable) { try TodoExchange.parse(Data("[1]".utf8)) }
    }
}

import Foundation
import Testing
@testable import Vela

/// 三种看法的过滤与排序(ADR-0056 第 4 条):工具与面板共用的这一份,两处不会说两样
@Suite("TodoQuery", .timeLimit(.minutes(5)))
struct TodoQueryTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    /// 2026-12-30(周三)12:00,东八区
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 12))!
    }

    private func day(_ month: Int, _ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    private func item(_ id: Int, title: String = "事", due: Date? = nil, hasTime: Bool = false,
                      doToday: Bool = false, done: Date? = nil) -> TodoItem {
        TodoItem(id: id, title: title, note: nil, priority: nil, due: due, dueHasTime: hasTime,
                 createdAt: Date(timeIntervalSince1970: 1), completedAt: done, doToday: doToday)
    }

    private func picked(_ view: TodoQuery.View, _ items: [TodoItem]) -> [Int] {
        var book = TodoBook()
        book.items = items
        return TodoQuery.items(book, view: view, now: now, calendar: calendar).map(\.id)
    }

    @Test("今天:到期在今天(只有日期与带时刻)、已过期的、标了「今天做」的;勾掉的、明天的、没到期没标记的不进")
    func todayView() {
        let items = [
            item(1, due: day(12, 30)), // 今天到期(只有日期)
            item(2, due: day(12, 30, hour: 18), hasTime: true), // 今天晚些到期
            item(3, due: day(12, 28)), // 已过期
            item(4, doToday: true), // 没到期,标了「今天做」
            item(5, due: day(12, 31)), // 明天:不进
            item(6), // 没到期没标记:不进
            item(7, due: day(12, 30), done: now), // 今天到期但勾掉了:不进
        ]
        #expect(picked(.today, items) == [3, 1, 2, 4])
    }

    @Test("全部:没做完的;已完成:做完的")
    func allAndDoneViews() {
        let items = [item(1), item(2, done: now), item(3)]
        #expect(picked(.all, items) == [1, 3])
        #expect(picked(.done, items) == [2])
    }

    @Test("排序:过期的最前(早的更前),再按到期早的,没到期没到期的按编号;「今天做」不改变次序")
    func ordering() {
        let items = [
            item(5, doToday: true), // 没到期:按编号排最后
            item(4, due: day(12, 31)), // 明天
            item(2, due: day(12, 29, hour: 9), hasTime: true), // 过期(昨天上午)
            item(1, due: day(12, 28)), // 过期(前天,最前)
            item(3, due: day(12, 30, hour: 8), hasTime: true), // 今天上午已过时刻:也算过期
        ]
        #expect(picked(.all, items) == [1, 2, 3, 4, 5])
    }

    @Test("过了时刻才算过期:带时刻的比时刻,只有日期的过了那天才算(TodoTools.overdue 的口径)")
    func overdueBoundary() {
        // 今天 09:00 到期,现在 12:00:过期;明天 09:00:没过期
        #expect(picked(.all, [item(1, due: day(12, 30, hour: 9), hasTime: true),
                              item(2, due: day(12, 31, hour: 9), hasTime: true)]) == [1, 2])
        #expect(TodoQuery.items(TodoBook(), view: .today, now: now, calendar: calendar).isEmpty)
    }

    @Test("看法的写法:中英文都认,认不出 nil;对话里的名字")
    func viewAccepting() {
        #expect(TodoQuery.View(accepting: "今天") == .today)
        #expect(TodoQuery.View(accepting: "today") == .today)
        #expect(TodoQuery.View(accepting: "全部") == .all)
        #expect(TodoQuery.View(accepting: "done") == .done)
        #expect(TodoQuery.View(accepting: "将来") == nil)
        #expect(TodoQuery.View.allCases.map(\.label) == ["今天", "全部", "已完成"])
    }
}

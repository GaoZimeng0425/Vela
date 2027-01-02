import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 假的通知中心:记下排着的与立刻弹的,不碰系统
final class FakeReminderCenter: ReminderCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [String: Reminder] = [:]
    private var shown: [Reminder] = []
    private var requests = 0
    private var replaces = 0
    private var withdraws = 0
    var status: ReminderAuthorization = .authorized

    func requestAuthorization() async -> ReminderAuthorization {
        lock.withLock { requests += 1 }
        return status
    }

    func authorization() async -> ReminderAuthorization { status }

    func replace(prefix: String, with reminders: [Reminder]) async throws {
        lock.withLock {
            replaces += 1
            waiting = waiting.filter { !$0.key.hasPrefix(prefix) }
            for reminder in reminders { waiting[reminder.identifier] = reminder }
        }
    }

    func withdraw(prefix: String) async {
        lock.withLock {
            withdraws += 1
            waiting = waiting.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    func post(_ reminder: Reminder) async {
        lock.withLock { shown.append(reminder) }
    }

    /// 排着的标识(字母序)
    var waitingIDs: [String] { lock.withLock { waiting.keys.sorted() } }
    func waiting(_ identifier: String) -> Reminder? { lock.withLock { waiting[identifier] } }
    var replaceCount: Int { lock.withLock { replaces } }
    var withdrawCount: Int { lock.withLock { withdraws } }
    var authorizationRequests: Int { lock.withLock { requests } }
    var posted: [Reminder] { lock.withLock { shown } }
}

/// 写不进盘的待办存取(通知上的按钮改不了账时用)
struct FailingTodoStore: TodoStoring {
    struct Refused: Error {}

    func read() -> TodoBook { TodoBook() }

    func modify(_ change: @Sendable (inout TodoBook) -> Void) throws -> TodoBook { throw Refused() }
}

/// 数写盘广播叫了几次(ADR-0056 起是小广播,`addCommitObserver`)
final class CommitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var books: [TodoBook] = []

    func record(_ book: TodoBook) { lock.withLock { books.append(book) } }

    var count: Int { lock.withLock { books.count } }
    var last: TodoBook? { lock.withLock { books.last } }
}

@MainActor
@Suite("TodoReminders", .timeLimit(.minutes(5)))
struct TodoReminderTests {
    /// 固定时区的日历与固定的「现在」(2027-01-05 周二 08:00):所有日期都从它推,不碰真实时钟。
    /// 都不挂在主线程上:传给存储的闭包是 `@Sendable` 的,里面也要调它们
    private nonisolated var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private nonisolated var now: Date { calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 8))! }
    private nonisolated var today: Date { calendar.startOfDay(for: now) }
    private nonisolated var evening: Date { at(today, 18, 30) }

    private nonisolated func item(_ id: Int, due: Date? = nil, hasTime: Bool = false, done: Date? = nil) -> TodoItem {
        TodoItem(id: id, title: "事情\(id)", note: nil, priority: nil, due: due, dueHasTime: hasTime,
                 createdAt: now, completedAt: done, doToday: false)
    }

    private nonisolated func at(_ day: Date, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
    }

    private nonisolated func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: today)! }

    /// 只属于这一次测试的用户默认值(名字与元组一起还回来,测完删掉那个域)
    private func scratchDefaults() -> (defaults: UserDefaults, name: String) {
        let name = TestTempRoot.suiteName("todoReminders")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    private func coordinator(_ store: any TodoStoring, center: FakeReminderCenter, defaults: UserDefaults) -> TodoReminderCoordinator {
        TodoReminderCoordinator(store: store, center: center, defaults: defaults, now: { self.now }, calendar: calendar)
    }

    // MARK: - 排哪些

    @Test("没做完、有到期、提醒时刻还在将来的才排;带时刻按时刻,只有日期按设置的钟点")
    func planning() {
        let book = TodoBook(items: [
            item(1, due: evening, hasTime: true), // 今天 18:30,带时刻
            item(2, due: today), // 只有日期,今天
            item(3, due: day(1)), // 只有日期,明天
            item(4, due: at(today, 7, 30), hasTime: true), // 今天 07:30,已经过了:不排
            item(5, due: evening, hasTime: true, done: now), // 做完的:不排
            item(6), // 没到期:不排
        ])
        let plan = TodoReminderPlanner.plan(book, allDayTime: (9, 0), now: now, calendar: calendar)
        #expect(plan.map(\.identifier) == ["todo-1", "todo-2", "todo-3"])
        #expect(plan.map(\.category) == [TodoReminderPlanner.timedCategory, TodoReminderPlanner.allDayCategory,
                                         TodoReminderPlanner.allDayCategory])
        #expect(plan.compactMap(\.fireAt) == [evening, at(today, 9), at(day(1), 9)])
        #expect(plan.map(\.body) == ["今天 18:30到期", "今天到期", "明天到期"])
        #expect(plan.map(\.title) == ["事情1", "事情2", "事情3"])
    }

    @Test("只有日期的钟点设成 10:30:今天到期的挪到那时,已经过了的钟点不排")
    func allDayClock() {
        let book = TodoBook(items: [item(1, due: today), item(2, due: day(-1))])
        let plan = TodoReminderPlanner.plan(book, allDayTime: (10, 30), now: now, calendar: calendar)
        #expect(plan.map(\.identifier) == ["todo-1"])
        #expect(plan.first?.fireAt == at(today, 10, 30))
    }

    @Test("提前 N 分钟:多排一条提前的,到点那条照排;提前的时刻过了只剩到点那条")
    func remindBefore() {
        var early = item(1, due: evening, hasTime: true)
        early.remindBefore = 90
        var late = item(2, due: at(today, 8, 10), hasTime: true)
        late.remindBefore = 30
        let plan = TodoReminderPlanner.plan(TodoBook(items: [early, late]), allDayTime: (9, 0), now: now, calendar: calendar)
        #expect(plan.map(\.identifier) == ["todo-1-early", "todo-1", "todo-2"])
        #expect(plan.first?.fireAt == at(today, 17))
        #expect(plan.first?.body == "还有 1 小时 30 分钟到期")
        #expect(plan.first?.category == TodoReminderPlanner.earlyCategory)
        #expect(plan.map(\.pinned) == [true, true, true])
        #expect(TodoReminderPlanner.itemID(from: "todo-1-early") == 1)
    }

    @Test("从标识认待办编号:只认 todo- 开头的")
    func itemID() {
        #expect(TodoReminderPlanner.itemID(from: "todo-7") == 7)
        #expect(TodoReminderPlanner.itemID(from: "todo-x") == nil)
        #expect(TodoReminderPlanner.itemID(from: "todo-") == nil)
        #expect(TodoReminderPlanner.itemID(from: "brief-1") == nil)
    }

    // MARK: - 开关与权限

    @Test("开关默认关:重排只撤不加;开了才排,关了撤光")
    func toggle() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        let store = InMemoryTodoStore()
        _ = try store.modify { $0.items.append(item(1, due: evening, hasTime: true)) }
        let coordinator = coordinator(store, center: center, defaults: scratch.defaults)

        await coordinator.reschedule()
        #expect(center.waitingIDs == [])
        #expect(center.withdrawCount == 1)
        #expect(center.replaceCount == 0)

        #expect(await coordinator.setEnabled(true))
        #expect(coordinator.isEnabled)
        #expect(center.authorizationRequests == 1)
        #expect(center.waitingIDs == ["todo-1"])

        #expect(await coordinator.setEnabled(false))
        #expect(center.waitingIDs == [])
        #expect(center.withdrawCount == 2)
        #expect(center.authorizationRequests == 1) // 关的时候不再要权限
    }

    @Test("系统不给发通知:开关开不成、退回关;开着的时候权限没了就撤光并说明")
    func denied() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        let store = InMemoryTodoStore()
        _ = try store.modify { $0.items.append(item(1, due: evening, hasTime: true)) }
        let coordinator = coordinator(store, center: center, defaults: scratch.defaults)

        center.status = .denied
        #expect(await coordinator.setEnabled(true) == false)
        #expect(coordinator.isEnabled == false)
        #expect(center.waitingIDs == [])
        #expect(await coordinator.authorizationProblem() == nil) // 开关关着就没什么可说的

        center.status = .authorized
        #expect(await coordinator.setEnabled(true))
        #expect(center.waitingIDs == ["todo-1"])

        center.status = .denied // 用户在系统设置里把 Vela 的通知关了
        await coordinator.reschedule()
        #expect(center.waitingIDs == [])
        #expect(await coordinator.authorizationProblem() == TodoReminderCoordinator.deniedText)
    }

    @Test("改「只有日期的钟点」后重排,按新钟点")
    func allDaySetting() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        let store = InMemoryTodoStore()
        _ = try store.modify { $0.items.append(item(1, due: today)) }
        let coordinator = coordinator(store, center: center, defaults: scratch.defaults)
        scratch.defaults.set(true, forKey: TodoReminderCoordinator.enabledKey)

        await coordinator.reschedule()
        #expect(center.waiting("todo-1")?.fireAt == at(today, 9)) // 没设过:默认 09:00

        scratch.defaults.set("10:30", forKey: TodoReminderCoordinator.allDayTimeKey)
        await coordinator.reschedule()
        #expect(center.waiting("todo-1")?.fireAt == at(today, 10, 30))
    }

    // MARK: - 账变了

    @Test("账写一次盘就重排一次;连着改三次只重排一次")
    func bookChangedDebounces() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        let store = InMemoryTodoStore()
        let coordinator = coordinator(store, center: center, defaults: scratch.defaults)
        scratch.defaults.set(true, forKey: TodoReminderCoordinator.enabledKey)

        _ = try store.modify { $0.items.append(item(1, due: evening, hasTime: true)) }
        _ = try store.modify { $0.items.append(item(2, due: at(today, 19))) }
        coordinator.bookChanged()
        _ = try store.modify { $0.items[0].completedAt = now }
        coordinator.bookChanged()
        _ = try store.modify { $0.items.append(item(3, due: day(2), hasTime: true)) }
        coordinator.bookChanged()
        await coordinator.settle()

        #expect(center.replaceCount == 1)
        #expect(center.waitingIDs == ["todo-2", "todo-3"])
    }

    @Test("文件版存取每写一次盘广播一次,带着改后的整份;写不了盘不广播")
    func storeNotifiesOnCommit() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        let commits = CommitLog()
        store.addCommitObserver { commits.record($0) }
        _ = try store.modify { $0.items.append(item(1)) }
        _ = try store.modify { $0.items[0].completedAt = now }
        #expect(commits.count == 2)
        #expect(commits.last?.items.map(\.number) == ["t1"])
        #expect(commits.last?.items.first?.isDone == true)

        // 父路径是个文件:建不出临时文件,写盘失败
        let blocker = TestTempRoot.url.appendingPathComponent("not-a-dir-\(UUID().uuidString)")
        try Data().write(to: blocker)
        let broken = TodoFileStore(url: blocker.appendingPathComponent("todos.json"))
        let refused = CommitLog()
        broken.addCommitObserver { refused.record($0) }
        #expect(throws: (any Error).self) { try broken.modify { $0.items.append(item(1)) } }
        #expect(refused.count == 0)
    }

    // MARK: - 通知上的按钮

    @Test("完成:勾掉;做完的、找不到的、不是待办的提醒都不动")
    func complete() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let store = InMemoryTodoStore()
        _ = try store.modify {
            $0.items.append(item(1, due: evening, hasTime: true))
            $0.items.append(item(2, due: evening, hasTime: true, done: now))
        }
        let coordinator = coordinator(store, center: FakeReminderCenter(), defaults: scratch.defaults)

        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "todo-1")
        #expect(store.read().items.map(\.completedAt) == [now, now])

        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "todo-9") // 早就删了
        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "brief-1") // 不是待办的
        await coordinator.handle(action: "com.apple.UNNotificationDefaultActionIdentifier", reminderID: "todo-1") // 点的是通知本体
        #expect(store.read().items.map(\.completedAt) == [now, now])
    }

    @Test("推迟:带时刻的推迟 1 小时;只有日期的挪到明天;已经过了的从现在算")
    func snooze() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let store = InMemoryTodoStore()
        _ = try store.modify {
            $0.items.append(item(1, due: evening, hasTime: true)) // 今天 18:30,还没到
            $0.items.append(item(2, due: day(-1))) // 只有日期,昨天(过期了)
            $0.items.append(item(3, due: day(2))) // 只有日期,后天
            $0.items.append(item(4, due: at(day(-1), 20), hasTime: true)) // 昨天 20:00(过期了)
        }
        let coordinator = coordinator(store, center: FakeReminderCenter(), defaults: scratch.defaults)

        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-1")
        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-2")
        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-3")
        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-4")

        let items = store.read().items
        #expect(items.map(\.due) == [at(today, 19, 30), day(1), day(3), at(today, 9)])
        #expect(items.map(\.dueHasTime) == [true, false, false, true])
    }

    @Test("重复的待办推迟只挪这一次:勾掉后下一次仍按原来的日子与钟点;重开再勾也一样")
    func snoozeKeepsSeries() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let store = InMemoryTodoStore()
        var daily = item(1, due: evening, hasTime: true)
        daily.repeats = TodoRepeat(.week)
        let source = daily
        _ = try store.modify {
            $0.items.append(source)
            $0.nextID = 2
        }
        let coordinator = coordinator(store, center: FakeReminderCenter(), defaults: scratch.defaults)

        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-1")
        await coordinator.handle(action: TodoReminderPlanner.snoozeAction, reminderID: "todo-1")
        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "todo-1")
        let next = at(day(7), 18, 30)
        #expect(store.read().items.last?.due == next)

        let calendar = calendar
        _ = try store.modify { $0.reopen(1, calendar: calendar) }
        #expect(store.read().items.count == 1)
        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "todo-1")
        #expect(store.read().items.last?.due == next)
    }

    @Test("按钮改不了账:立刻弹一条「没改成」")
    func buttonFails() async {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        let coordinator = coordinator(FailingTodoStore(), center: center, defaults: scratch.defaults)

        await coordinator.handle(action: TodoReminderPlanner.completeAction, reminderID: "todo-1")
        #expect(center.posted.map(\.title) == ["没改成"])
        #expect(center.posted.first?.body.hasPrefix("待办 t1 没改成:") == true)
    }
}

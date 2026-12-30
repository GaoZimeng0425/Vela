import Foundation
import TaskBoard
import Testing
@testable import Vela

/// 待办交接的协调器(ADR-0056 第 10、11 条):真的 `TaskLedger` 喂合成事件——完成自动勾、失败与停止标「没办成」、
/// 手动先勾的跳过、删掉的静默跳过、放回补收尾、重派替换、重放幂等、对话里那一声
@MainActor
@Suite("TodoHandoff", .timeLimit(.minutes(5)))
struct TodoHandoffTests {
    /// 广播那一声收到的句子(锁着写:settle 在看板 apply 的调用线程上跑)
    private final class SayBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var said: [String] { lock.withLock { lines } }
        func say(_ line: String) { lock.withLock { lines.append(line) } }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private nonisolated func item(_ id: Int, title: String = "买牛奶", done: Date? = nil,
                                  handoff: TodoHandoff? = nil) -> TodoItem {
        TodoItem(id: id, title: title, note: nil, priority: nil, due: nil, dueHasTime: false,
                 createdAt: Date(timeIntervalSince1970: 1), completedAt: done, doToday: false, handoff: handoff)
    }

    private nonisolated func handoff(taskID: String, outcome: TodoHandoff.Outcome? = nil) -> TodoHandoff {
        TodoHandoff(taskID: taskID, dispatchedAt: Date(timeIntervalSince1970: 10), outcome: outcome,
                    settledAt: outcome == nil ? nil : Date(timeIntervalSince1970: 20))
    }

    /// 建好账(一条开着交接的待办)与协调器;看板由测试先建好传入(喂事件、断言都用它)。
    /// 返回(协调器、账、说出口的话)
    private func rig(board: TaskLedger, book: @escaping @Sendable (inout TodoBook) -> Void = { _ in })
        -> (TodoHandoffCoordinator, InMemoryTodoStore, SayBox) {
        let store = InMemoryTodoStore()
        _ = try! store.modify(book)
        let say = SayBox()
        let coordinator = TodoHandoffCoordinator(store: store, board: board) { say.say($0) }
        return (coordinator, store, say)
    }

    /// 往看板上派一件带 `todo` 的活,返回任务号
    private func dispatch(_ board: TaskLedger, seq: Int, taskID: String, todo: String? = "t5") throws {
        var body: [String: String] = ["instruction": "去买牛奶"]
        if let todo { body["todo"] = todo }
        try board.apply(TaskBoardEvent(seq: seq, type: "task.desktop", subject: taskID, source: "main",
                                       recordedAt: Double(seq), body: try JSONEncoder().encode(body)))
    }

    /// 喂一条结果事件
    private func finish(_ board: TaskLedger, seq: Int, taskID: String, type: String, reason: String? = nil) throws {
        var body: [String: String] = type == "task.completed" ? ["conclusion": "买到了"] : ["reason": reason ?? "error"]
        body["journalID"] = "j-\(seq)"
        try board.apply(TaskBoardEvent(seq: seq, type: type, subject: taskID, source: "desktop",
                                       recordedAt: Double(seq), body: try JSONEncoder().encode(body)))
    }

    private func state(_ store: InMemoryTodoStore, _ id: Int) -> (done: Bool, handoff: TodoHandoff?) {
        let item = store.read().items.first { $0.id == id }!
        return (item.isDone, item.handoff)
    }

    @Test("完成 → 自动勾掉,完成时刻取卡上的;对话里说一声")
    func completedChecksOff() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed")
        let after = state(store, 5)
        #expect(after.done)
        #expect(after.handoff?.outcome == .completed)
        #expect(after.handoff?.settledAt == Date(timeIntervalSince1970: 2)) // 取卡上的结束时刻
        #expect(say.said == ["待办 t5「买牛奶」已随任务 t-abc 完成勾掉"])
    }

    @Test("失败与停止 → 标「没办成」不勾;两个说法都是「没办成」那句")
    func failedAndStoppedMarkUnfinished() throws {
        for (type, reason) in [("task.failed", "error"), ("task.failed", "stopped")] {
            let board = TaskLedger()
            let (coordinator, store, say) = rig(board: board) { book in
                book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
            }
            coordinator.follow()
            try dispatch(board, seq: 1, taskID: "t-abc")
            try finish(board, seq: 2, taskID: "t-abc", type: type, reason: reason)
            let after = state(store, 5)
            #expect(!after.done) // 标「没办成」不勾
            #expect(after.handoff?.outcome == (reason == "stopped" ? .stopped : .failed))
            #expect(say.said == ["任务 t-abc 没办成,待办 t5 已标「没办成」"])
        }
    }

    @Test("只认现在的 handoff:卡对不上号的(旧任务、没交接的卡)不碰")
    func onlyCurrentHandoff() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [
                item(5, handoff: handoff(taskID: "t-abc")),
                item(6), // 没交接
            ]
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-old", todo: "t5") // 旧任务号派活也带着 todo,但待办现在认的是 t-abc
        try dispatch(board, seq: 2, taskID: "t-nobody", todo: nil) // 不来自待办
        try finish(board, seq: 3, taskID: "t-old", type: "task.completed")
        try finish(board, seq: 4, taskID: "t-nobody", type: "task.completed")
        #expect(state(store, 5).done == false && state(store, 5).handoff?.taskID == "t-abc")
        #expect(state(store, 6).done == false)
        #expect(say.said.isEmpty)
        try dispatch(board, seq: 6, taskID: "t-abc") // 待办认的这件派出去了(带 todo)
        try finish(board, seq: 7, taskID: "t-abc", type: "task.completed") // 对上号的才动
        #expect(state(store, 5).done)
        #expect(say.said.count == 1)
    }

    @Test("手动先勾的不再动(交接原样);删掉的静默跳过、对话里不说")
    func manualAndDeletedSkip() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            // 5 是用户手动勾掉的(勾在结果回来之前);6 交出去了、被用户删了
            book.items = [item(5, done: Date(timeIntervalSince1970: 5), handoff: handoff(taskID: "t-abc")),
                          item(6, title: "还书", handoff: handoff(taskID: "t-abc"))]
            book.remove(6, at: Date(timeIntervalSince1970: 6))
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed")
        let after = state(store, 5)
        #expect(after.done)
        #expect(store.read().items.first { $0.id == 5 }?.completedAt == Date(timeIntervalSince1970: 5)) // 勾的时刻没被改
        #expect(after.handoff?.outcome == nil) // 已勾的不再动,交接原样
        #expect(store.read().items.contains { $0.id == 6 } == false) // 删掉的不回来
        #expect(say.said.isEmpty) // 手动勾的不说,删掉的静默
    }

    @Test("对话里那一声只念实际结清的:一条手动先勾、一条自动结,只说后者(评审建议 7)")
    func announcesOnlySettled() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, done: Date(timeIntervalSince1970: 5), handoff: handoff(taskID: "t-abc")),
                          item(6, title: "还书", handoff: handoff(taskID: "t-abc"))]
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed")
        #expect(state(store, 5).done && state(store, 5).handoff?.outcome == nil) // 手动勾的不动
        let after = state(store, 6)
        #expect(after.done && after.handoff?.outcome == .completed) // 自动结的才动
        #expect(say.said == ["待办 t6「还书」已随任务 t-abc 完成勾掉"]) // 只念实际结清的
    }

    @Test("重放幂等:已结过局的不重复动、时刻不换、不重复说")
    func replayIdempotent() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed")
        let afterFirst = state(store, 5)
        // 同一张已结束的卡再结一遍(重放、启动扫描会重喂):已结过局的不动
        coordinator.settle(try #require(board.card(taskID: "t-abc")))
        #expect(state(store, 5) == afterFirst)
        #expect(say.said.count == 1)
    }

    @Test("接上时扫一遍已结束的卡:任务先结束、协调器后接,也补上")
    func catchesUpOnFinishedCards() throws {
        let board = TaskLedger()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed") // 先结束
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
        }
        coordinator.follow() // 后接
        #expect(state(store, 5).done)
        #expect(say.said == ["待办 t5「买牛奶」已随任务 t-abc 完成勾掉"])
    }

    @Test("重派替换:旧任务的结果回来不碰,新任务的结果才结(旧号不碰)")
    func redispatchReplacesHandoff() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.failed") // 第一件没办成
        #expect(state(store, 5).handoff?.outcome == .failed)
        // 任务结束后再交:新关联整条替换旧的
        _ = try store.modify { book in
            book.items[0].handoff = handoff(taskID: "t-new")
        }
        try dispatch(board, seq: 3, taskID: "t-new")
        // 旧号的卡再结一遍(启动扫描、重复通知都会重喂已结束的卡):待办认的是现在的 t-new(开着),不碰
        coordinator.settle(try #require(board.card(taskID: "t-abc")))
        let redispatched = state(store, 5).handoff
        #expect(state(store, 5).done == false && redispatched?.isOpen == true && redispatched?.taskID == "t-new")
        try finish(board, seq: 5, taskID: "t-new", type: "task.completed") // 新任务成了
        let after = state(store, 5)
        #expect(after.done && after.handoff?.outcome == .completed && after.handoff?.taskID == "t-new")
        #expect(say.said == ["任务 t-abc 没办成,待办 t5 已标「没办成」", "待办 t5「买牛奶」已随任务 t-new 完成勾掉"])
    }

    @Test("放回补收尾:撤销放回的那条,看板上那件已结束 → 补一次勾掉或标没办成;还没结束的不动")
    func settleAfterRestore() throws {
        let board = TaskLedger()
        let (coordinator, store, say) = rig(board: board) { book in
            book.items = [item(5, handoff: handoff(taskID: "t-abc"))]
            book.remove(5, at: Date(timeIntervalSince1970: 15)) // 用户把交出去的这条删了
        }
        coordinator.follow()
        try dispatch(board, seq: 1, taskID: "t-abc")
        try finish(board, seq: 2, taskID: "t-abc", type: "task.completed") // 结束时它已删:静默跳过
        #expect(say.said.isEmpty && store.read().items.isEmpty)
        // 从撤销条放回:放回那一刻补收尾
        _ = try store.modify { _ = $0.restore(5) }
        coordinator.settleAfterRestore(itemID: 5)
        let after = state(store, 5)
        #expect(after.done && after.handoff?.outcome == .completed)
        #expect(after.handoff?.settledAt == Date(timeIntervalSince1970: 2))
        #expect(say.said == ["待办 t5「买牛奶」已随任务 t-abc 完成勾掉"])

        // 还没结束的:放回不补,等它真的结束
        let openBoard = TaskLedger()
        let (lateCoordinator, lateStore, lateSay) = rig(board: openBoard) { book in
            book.items = [item(7, title: "还愿", handoff: handoff(taskID: "t-open"))]
            book.remove(7, at: Date(timeIntervalSince1970: 15))
        }
        lateCoordinator.follow()
        try dispatch(openBoard, seq: 3, taskID: "t-open")
        _ = try lateStore.modify { _ = $0.restore(7) }
        lateCoordinator.settleAfterRestore(itemID: 7)
        #expect(lateStore.read().items.first { $0.id == 7 }?.isDone == false)
        #expect(lateSay.said.isEmpty)
    }

    @Test("看板建卡记上来自哪条待办:事件体 todo 读出编号,读不出当没有")
    func cardRecordsTodoNumber() throws {
        let board = TaskLedger()
        try dispatch(board, seq: 1, taskID: "t-abc", todo: "t5")
        try dispatch(board, seq: 2, taskID: "t-def", todo: nil)
        try dispatch(board, seq: 3, taskID: "t-ghi", todo: "99") // 裸数字也认
        #expect(board.card(taskID: "t-abc")?.todoNumber == 5)
        #expect(board.card(taskID: "t-def")?.todoNumber == nil)
        #expect(board.card(taskID: "t-ghi")?.todoNumber == 99)
    }

    @Test("面板那句固定话:整句是这个句式才认出编号")
    func sentenceRoundTrip() {
        #expect(TodoHandoffSentence.render(number: 5, title: "买牛奶") == "把待办 t5 交给 Vela 办:买牛奶")
        #expect(TodoHandoffSentence.number(in: "把待办 t5 交给 Vela 办:买牛奶") == 5)
        #expect(TodoHandoffSentence.number(in: "把待办 t12 交给 Vela 办: 交房租 ") == 12)
        // 认不出的都不认
        #expect(TodoHandoffSentence.number(in: "把 t5 交给 Vela 办:买牛奶") == nil) // 少了「待办」
        #expect(TodoHandoffSentence.number(in: "把待办 tx 交给 Vela 办:买牛奶") == nil)
        #expect(TodoHandoffSentence.number(in: "把待办 t5 交给 Vela 办:") == nil) // 没有标题
        #expect(TodoHandoffSentence.number(in: "把待办 t5 办了吧") == nil)
        #expect(TodoHandoffSentence.number(in: "帮我把待办 t5 交给 Vela 办:买牛奶") == nil) // 不是整句
        #expect(TodoHandoffSentence.number(in: "把待办 t0 交给 Vela 办:买牛奶") == nil)
    }
}

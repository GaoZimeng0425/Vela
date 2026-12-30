import Foundation
import Testing
@testable import TaskBoard

/// 看板的同步观察:apply 返回前在调用方线程上调;cancel 即注销;多个观察方各自独立。
@Suite("TaskLedger 同步观察", .timeLimit(.minutes(5)))
struct CardObservationTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var cards: [TaskCard] = []
        func add(_ card: TaskCard) { lock.withLock { cards.append(card) } }
        var all: [TaskCard] { lock.withLock { cards } }
    }

    @Test("apply 返回时观察方已收到这张卡的新状态;套不上的不调")
    func calledBeforeApplyReturns() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("ghost", "start")
        script.completed("t1")
        let board = TaskLedger()
        let first = Seen()
        let second = Seen()
        let a = board.observeCards { first.add($0) }
        let b = board.observeCards { second.add($0) }
        defer { a.cancel(); b.cancel() }
        try board.apply(script.events[0])
        #expect(first.all.map(\.column) == [.dispatched])
        #expect(throws: TaskBoardRejection.self) { try board.apply(script.events[1]) }
        #expect(first.all.count == 1)
        try board.apply(script.events[2])
        #expect(first.all.map(\.column) == [.dispatched, .completed])
        #expect(second.all == first.all)
    }

    @Test("cancel 后不再调,别的观察方不受影响;重复 cancel 无害")
    func cancelStops() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.completed("t1")
        let board = TaskLedger()
        let gone = Seen()
        let kept = Seen()
        let a = board.observeCards { gone.add($0) }
        let b = board.observeCards { kept.add($0) }
        defer { b.cancel() }
        try board.apply(script.events[0])
        a.cancel()
        a.cancel()
        try board.apply(script.events[1])
        #expect(gone.all.count == 1)
        #expect(kept.all.count == 2)
    }
}

import Foundation
import GRDB
import Testing
@testable import EventCore

/// connect(.replay) 的「重放那一遍结束」回报(onReplayEnded):走完、中途停下都回报一次。
@Suite("ReplayEnding", .timeLimit(.minutes(1)))
struct ReplayEndingTests {
    /// 回报只收一次;等它到来
    final class EndingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ReplayEnding] = []
        var handler: @Sendable (ReplayEnding) -> Void {
            { [self] ending in
                lock.withLock { items.append(ending) }
                TestPulse.shared.fire()
            }
        }
        var all: [ReplayEnding] { lock.withLock { items } }
    }

    private func hub(_ store: EventStore) -> EventHub {
        EventHub(store: store, routes: RouteTable(nodes: [:], routes: [Route(from: "test.tick", to: "n")]))
    }

    @Test("重放走完:回报 .finished;最后一条读不出也照样走完")
    func finishedEvenWithUnreadableLast() async throws {
        let store = EventStore.inMemory()
        let hub = hub(store)
        for id in ["1", "2", "3"] { await hub.receive(sourceEvent(id), from: "timer") }
        try await store.db.write { try $0.execute(sql: "UPDATE event SET body = 'not json' WHERE seq = 3") }
        let node = RecordingNode("n")
        let box = EndingBox()
        await hub.connect(node, start: .replay(from: 0), onReplayEnded: box.handler)
        await until { box.all == [.finished] }
        #expect(node.handled.map(\.seq) == [1, 2])
    }

    @Test("投递状态写不进:重放中途停下,回报 .interrupted")
    func interruptedWhenStateWriteFails() async throws {
        let store = EventStore.inMemory()
        let hub = hub(store)
        for id in ["1", "2"] { await hub.receive(sourceEvent(id), from: "timer") }
        try await store.db.write {
            try $0.execute(sql: "CREATE TRIGGER fail_mark BEFORE UPDATE ON delivery BEGIN SELECT RAISE(ABORT, 'injected'); END")
        }
        let problems = ProblemSink()
        let failing = EventHub(store: store, routes: await hub.routes, onProblem: problems.handler)
        let box = EndingBox()
        await failing.connect(RecordingNode("n"), start: .replay(from: 0), onReplayEnded: box.handler)
        await until { box.all == [.interrupted] }
        #expect(problems.errors.contains { $0.area == .storage })
    }

    @Test("日志库打不开:接不上,回报 .interrupted")
    func interruptedWhenUnavailable() async {
        let hub = EventHub(unavailable: "坏了")
        let box = EndingBox()
        await hub.connect(RecordingNode("n"), start: .replay(from: 0), onReplayEnded: box.handler)
        await until { box.all == [.interrupted] }  // 回调在后台任务里调
    }

    @Test("重放途中被断开:节点交完手上那条后回报 .interrupted,只一次")
    func interruptedOnceWhenDisconnected() async throws {
        let store = EventStore.inMemory()
        let hub = hub(store)
        for id in ["1", "2", "3"] { await hub.receive(sourceEvent(id), from: "timer") }
        let gate = Gate()
        let blocking = RecordingNode("n") { _, _ in await gate.waitIgnoringCancellation() }
        let box = EndingBox()
        await hub.connect(blocking, start: .replay(from: 0), onReplayEnded: box.handler)
        await until { blocking.handled.count == 1 }
        await hub.disconnect("n")
        #expect(box.all.isEmpty)  // handle 还没结束:这一遍没结束,不回报
        await gate.open()
        await until { box.all == [.interrupted] }
        // 哨兵:同 id 重连的新循环要等旧循环整个退出才开始(见 EventHub 重连用例);新节点取完剩下两条时旧循环早已结束,
        // 它若还会再回报,此刻已经回报了
        let next = RecordingNode("n")
        await hub.connect(next)
        await until { next.handled.count == 2 }
        #expect(box.all == [.interrupted])
        #expect(blocking.handled.map(\.seq) == [1])
        #expect(next.handled.map(\.seq) == [2, 3])
    }

    @Test("resume 不回报")
    func resumeDoesNotReport() async throws {
        let store = EventStore.inMemory()
        let hub = hub(store)
        await hub.receive(sourceEvent("1"), from: "timer")
        let node = RecordingNode("n")
        let box = EndingBox()
        await hub.connect(node, onReplayEnded: box.handler)
        await until { node.handled.count == 1 }
        #expect(box.all.isEmpty)
    }
}

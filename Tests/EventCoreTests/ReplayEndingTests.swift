import Foundation
import GRDB
import Testing
@testable import EventCore

/// connect(.replay) 的「重放那一遍结束」回报(onReplayEnded):走完、中途停下都回报一次。
@Suite("ReplayEnding")
struct ReplayEndingTests {
    /// 回报只收一次;等它到来
    final class EndingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ReplayEnding] = []
        var handler: @Sendable (ReplayEnding) -> Void { { [self] ending in lock.withLock { items.append(ending) } } }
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
        #expect(await eventually { box.all == [.finished] })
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
        #expect(await eventually { box.all == [.interrupted] })
        #expect(problems.errors.contains { $0.area == .storage })
    }

    @Test("日志库打不开:接不上,回报 .interrupted")
    func interruptedWhenUnavailable() async {
        let hub = EventHub(unavailable: "坏了")
        let box = EndingBox()
        await hub.connect(RecordingNode("n"), start: .replay(from: 0), onReplayEnded: box.handler)
        #expect(box.all == [.interrupted])
    }

    @Test("resume 不回报")
    func resumeDoesNotReport() async throws {
        let store = EventStore.inMemory()
        let hub = hub(store)
        await hub.receive(sourceEvent("1"), from: "timer")
        let node = RecordingNode("n")
        let box = EndingBox()
        await hub.connect(node, onReplayEnded: box.handler)
        #expect(await eventually { node.handled.count == 1 })
        #expect(box.all.isEmpty)
    }
}

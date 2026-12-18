import Foundation
import Testing
import TestWaits
@testable import EventCore

/// 日志库的只读变更通知:写入提交后推一次,没写不推,多订阅各自一条,取消即注销。
@Suite("EventStore 变更通知", .timeLimit(.minutes(1)))
struct EventStoreChangesTests {
    private func append(_ store: EventStore, _ id: String, targets: [String] = ["x"]) throws -> SubscriberEvent? {
        try store.append(sourceEvent(id, "test.tick"), source: "timer", hops: 0, rootSeq: nil, recordedAt: 10, targets: targets)
    }

    @Test("收下事件、记已取 / 出错、批量记出错:每次提交后推一次,各订阅方都收到")
    func notifiesAfterWrites() async throws {
        let store = EventStore.inMemory()
        var first = store.changes().makeAsyncIterator()
        var second = store.changes().makeAsyncIterator()
        let a = try #require(try append(store, "a"))
        // 订阅带无界缓冲:先写后等的都从缓冲立刻交回;实现退化不再推时到点报红,不再挂住。
        // 日志库活着流就不会终止,bounded 交回 nil 只能是等超了,内层不是 nil 的情况不存在
        #expect(await TestWaits.bounded { await first.next() } != nil)
        #expect(await TestWaits.bounded { await second.next() } != nil)
        // 收到通知时写入已提交:读得到
        #expect(try store.deliveries(for: "x").map(\.seq) == [a.seq])
        try store.markTaken(node: "x", seq: a.seq)
        #expect(await TestWaits.bounded { await first.next() } != nil)
        #expect(try store.deliveries(for: "x").first?.state == .taken)
        _ = try append(store, "b")
        _ = await TestWaits.bounded { await first.next() }
        #expect(try store.failPending(node: "x", upTo: 100, reason: "丢弃") == 1)
        #expect(await TestWaits.bounded { await first.next() } != nil)
        #expect(try store.deliveries(for: "x", states: [.failed]).count == 1)
    }

    @Test("没写东西不推:重复的事件、没有可改的批量记出错")
    func silentWithoutWrites() async throws {
        var store: EventStore? = EventStore.inMemory()
        _ = try append(store!, "a")
        let changes = store!.changes()
        #expect(try append(store!, "a") == nil)  // 重复
        #expect(try store!.failPending(node: "nobody", upTo: 100, reason: "丢弃") == 0)
        store = nil  // 日志库释放:流结束,数得清推过几次
        // 等流结束:日志库一直不释放(实现退化)时到上限报红、按「数不清」记一条,不再挂住
        let counted = await TestWaits.bounded { () -> Int in
            var count = 0
            for await _ in changes { count += 1 }
            return count
        }
        #expect(counted == 0)
    }

    @Test("取消订阅即注销,不留残留")
    func cancelUnsubscribes() async throws {
        let store = EventStore.inMemory()
        let changes = store.changes()
        #expect(store.writes.subscriberCount == 1)
        let listening = Task { for await _ in changes {} }
        listening.cancel()
        _ = await TestWaits.finished(listening)
        #expect(store.writes.subscriberCount == 0)
        _ = try append(store, "a")  // 注销后写入照常
        #expect(try store.events(in: 0...10).events.count == 1)
    }
}

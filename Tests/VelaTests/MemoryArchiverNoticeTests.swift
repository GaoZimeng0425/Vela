import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Memory
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 记忆后台写的只读通知,与跟随看板的同步排队:看板 apply 返回时档案已排进队列,等队列就等得到。
@Suite("MemoryArchiver 通知", .timeLimit(.minutes(1)))
struct MemoryArchiverNoticeTests {
    private func store() -> MemoryStore {
        MemoryStore(directory: TestTempRoot.url.appendingPathComponent("vela-archiver-notice-\(UUID().uuidString)"))
    }

    private func event(_ seq: Int, _ type: String, _ body: String = "{}") -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: "t-1", source: seq == 1 ? "main" : "desktop",
                       recordedAt: 1_765_500_000 + Double(seq), body: Data(body.utf8))
    }

    @Test("跟随看板:卡一结束,apply 返回前就排进了队列——等队列做完,档案已在")
    func followQueuesBeforeApplyReturns() async throws {
        let memory = store()
        let archiver = MemoryArchiver(store: memory)
        let board = TaskLedger()
        let follow = archiver.follow(board, now: Date(timeIntervalSince1970: 1_765_600_000))
        defer { follow.cancel() }
        try board.apply(event(1, "task.desktop", #"{"instruction":"建备忘录"}"#))
        try board.apply(event(2, "task.completed", #"{"conclusion":"建好了"}"#))
        await archiver.waitUntilDrained()
        #expect(memory.taskArchive(taskID: "t-1")?.conclusion == "建好了")
    }

    @Test("停止跟随后不再写")
    func cancelStopsFollowing() async throws {
        let memory = store()
        let archiver = MemoryArchiver(store: memory)
        let board = TaskLedger()
        archiver.follow(board, now: Date(timeIntervalSince1970: 1_765_600_000)).cancel()
        try board.apply(event(1, "task.desktop", #"{"instruction":"建备忘录"}"#))
        try board.apply(event(2, "task.completed", #"{"conclusion":"建好了"}"#))
        await archiver.waitUntilDrained()
        #expect(memory.taskArchive(taskID: "t-1") == nil)
    }

    @Test("等归档队列有上限:队列被占住时到点记一条失败、不挂住;放开后等得到")
    func drainWaitIsBounded() async {
        let archiver = MemoryArchiver(store: store())
        let gate = DispatchSemaphore(value: 0)
        archiver.queue.async { gate.wait() }
        await withKnownIssue { await archiver.waitUntilDrained(within: .milliseconds(50)) }
        gate.signal()
        await archiver.waitUntilDrained()
    }

    @Test("每做完一条后台写推一次:任务档案推任务号、检查点推出处;各订阅方都收到")
    func writtenNotifies() async throws {
        let memory = store()
        let archiver = MemoryArchiver(store: memory)
        var first = archiver.written().makeAsyncIterator()
        var second = archiver.written().makeAsyncIterator()
        let board = TaskLedger()
        try board.apply(event(1, "task.desktop", #"{"instruction":"建备忘录"}"#))
        let card = try board.apply(event(2, "task.completed", #"{"conclusion":"建好了"}"#))
        archiver.archiveLater(card)
        archiver.saveCheckpointLater(CheckpointRecord(journalID: "j-1", ledgerSeq: 7, text: "检查点",
                                                      recordedAt: Date(timeIntervalSince1970: 1_765_500_000)))
        // 等通知:实现退化、一直不推时到上限(默认 5 秒)报红,不再挂住(到上限交回 nil,这些断言跟着红)
        #expect(await TestWaits.bounded { await first.next() } ?? nil == .task("t-1"))
        #expect(memory.taskArchive(taskID: "t-1") != nil)  // 推的时候已写完
        #expect(await TestWaits.bounded { await first.next() } ?? nil == .checkpoint(journalID: "j-1", ledgerSeq: 7))
        #expect(memory.hasCheckpoint(journalID: "j-1", ledgerSeq: 7))
        #expect(await TestWaits.bounded { await second.next() } ?? nil == .task("t-1"))
        #expect(await TestWaits.bounded { await second.next() } ?? nil == .checkpoint(journalID: "j-1", ledgerSeq: 7))
    }
}

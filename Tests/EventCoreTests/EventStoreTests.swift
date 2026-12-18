import Foundation
import GRDB
import Testing
@testable import EventCore

/// 日志库(ADR-0023 第 10 节):事务、去重、重启、启动界线、查询与导出、读不出的行。
@Suite("EventStore", .timeLimit(.minutes(1)))
struct EventStoreTests {
    private func append(_ store: EventStore, _ id: String, type: String = "test.tick", source: String = "timer",
                        hops: Int = 0, rootSeq: Int? = nil, targets: [String] = []) throws -> SubscriberEvent? {
        try store.append(sourceEvent(id, type), source: source, hops: hops, rootSeq: rootSeq,
                         recordedAt: 10, targets: targets)
    }

    @Test("一次事务写事件与投递;重复不占序号;序号接着最大值编")
    func appendAndDedup() throws {
        let store = EventStore.inMemory()
        let a = try #require(try append(store, "a", targets: ["x", "y"]))
        #expect(a.seq == 1 && a.rootSeq == 1 && a.hops == 0)
        #expect(try append(store, "a") == nil)
        #expect(try append(store, "a", source: "other")?.seq == 2)  // 去重按来源区分
        #expect(try store.deliveries(for: "x").map(\.seq) == [1])
        #expect(try store.deliveries(for: "y").first?.state == .pending)
        let child = try #require(try append(store, "c", hops: 3, rootSeq: 1))
        #expect(child.seq == 3 && child.rootSeq == 1 && child.hops == 3)
    }

    @Test("编码失败(body 含 NaN)= 抛错,什么都没写")
    func encodingFailureWritesNothing() throws {
        let store = EventStore.inMemory()
        #expect(throws: (any Error).self) {
            try store.append(sourceEvent("nan", body: .number(.nan)), source: "t", hops: 0, rootSeq: nil, recordedAt: 0, targets: ["x"])
        }
        #expect(try store.events(in: 0...100).events.isEmpty)
        #expect(try append(store, "ok")?.seq == 1)
    }

    @Test("记已取 / 出错:状态与原因,处理位置只往前走")
    func markAndCursor() throws {
        let store = EventStore.inMemory()
        for id in ["a", "b", "c"] { _ = try append(store, id, targets: ["n"]) }
        #expect(try store.cursor(for: "n") == nil)
        try store.markTaken(node: "n", seq: 1)
        try store.markFailed(node: "n", seq: 3, reason: "坏了")
        try store.markTaken(node: "n", seq: 2)  // 重放时可能往回记:处理位置不倒退
        #expect(try store.cursor(for: "n") == 3)
        let all = try store.deliveries(for: "n")
        #expect(all.map(\.state) == [.taken, .taken, .failed])
        #expect(all.last?.reason == "坏了")
        #expect(try store.deliveries(for: "n", states: [.pending]).isEmpty)
    }

    @Test("重启:已提交事件一条不少,待取与之前一致,启动界线 = 打开时最大序号")
    func reopenKeepsEverything() throws {
        let url = tempURL()
        do {
            let store = try EventStore(url: url)
            #expect(store.startupBoundary == 0)
            for i in 1...5 { _ = try append(store, "e\(i)", targets: ["n"]) }
            try store.markTaken(node: "n", seq: 1)
            try store.markTaken(node: "n", seq: 2)
        }
        let reopened = try EventStore(url: url)
        #expect(reopened.startupBoundary == 5)
        #expect(try reopened.events(in: 1...5).events.map(\.id) == ["e1", "e2", "e3", "e4", "e5"])
        #expect(try reopened.deliveries(for: "n", states: [.pending]).map(\.seq) == [3, 4, 5])
        #expect(try append(reopened, "e1") == nil)
        #expect(try append(reopened, "e6")?.seq == 6)
    }

    @Test("启动界线丢弃:不大于界线的待取记出错带原因,界线之后的不动")
    func failPendingUpToBoundary() throws {
        let url = tempURL()
        do {
            let store = try EventStore(url: url)
            for i in 1...3 { _ = try append(store, "e\(i)", targets: ["worker"]) }
            try store.markTaken(node: "worker", seq: 1)
        }
        let store = try EventStore(url: url)
        _ = try append(store, "e4", targets: ["worker"])
        let count = try store.failPending(node: "worker", upTo: store.startupBoundary, reason: "进程重启时丢弃")
        #expect(count == 2)
        let all = try store.deliveries(for: "worker")
        #expect(all.map(\.state) == [.taken, .failed, .failed, .pending])
        #expect(all[1].reason == "进程重启时丢弃")
        #expect(try store.cursor(for: "worker") == 3)
    }

    @Test("查询三种:按区间、按类型(精确 / 通配跨段)、按根序号")
    func queries() throws {
        let store = EventStore.inMemory()
        _ = try append(store, "1", type: "task.desktop")
        _ = try append(store, "2", type: "task.desktop.notice", rootSeq: 1)
        _ = try append(store, "3", type: "task")
        _ = try append(store, "4", type: "input.typed")
        _ = try append(store, "5", type: "task.completed", rootSeq: 1)
        #expect(try store.events(in: 2...4).events.map(\.seq) == [2, 3, 4])
        #expect(try store.events(ofType: "task.*").events.map(\.seq) == [1, 2, 5])
        #expect(try store.events(ofType: "task").events.map(\.seq) == [3])
        #expect(try store.events(ofType: "task.desktop.*").events.map(\.seq) == [2])
        #expect(try store.events(rootSeq: 1).events.map(\.seq) == [1, 2, 5])
    }

    @Test("通配查询按字节区间:非 ASCII 前缀、相邻前缀都不串")
    func wildcardQueryNonASCII() throws {
        let store = EventStore.inMemory()
        _ = try append(store, "1", type: "任务.桌面")
        _ = try append(store, "2", type: "任务/x")
        _ = try append(store, "3", type: "任务")
        _ = try append(store, "4", type: "任务.桌面.捎话")
        _ = try append(store, "5", type: "任务A.x")
        #expect(try store.events(ofType: "任务.*").events.map(\.seq) == [1, 4])
    }

    @Test("导出再读入逐项相等(按区间与按根序号)")
    func exportRoundTrip() throws {
        let store = EventStore.inMemory()
        _ = try store.append(SourceEvent(id: "a", type: "task.desktop", subject: "T1", summary: "派活",
                                         body: .object(["n": .number(1.5), "ok": .bool(true), "x": .null]),
                                         link: URL(string: "https://example.com/a"), occurredAt: 7),
                             source: "main", hops: 0, rootSeq: nil, recordedAt: 8, targets: [])
        _ = try append(store, "b", type: "task.progress", hops: 1, rootSeq: 1)
        _ = try append(store, "c", type: "other")
        let byRange = tempURL("jsonl")
        let exported = try store.export(seqs: 1...2, to: byRange)
        let read = try EventStore.readExport(byRange)
        #expect(read.events == exported.events)
        #expect(read.events.map(\.seq) == [1, 2])
        #expect(read.unreadable.isEmpty)
        let byRoot = tempURL("jsonl")
        try store.export(rootSeq: 1, to: byRoot)
        #expect(try EventStore.readExport(byRoot).events == store.events(rootSeq: 1).events)
    }

    @Test("导出文件里的坏行带行号报出、跳过")
    func exportBadLine() throws {
        let store = EventStore.inMemory()
        _ = try append(store, "a")
        let url = tempURL("jsonl")
        try store.export(seqs: 1...1, to: url)
        var data = try Data(contentsOf: url)
        data.append(Data("\n{garbage\n".utf8))  // 空行也计行号
        try data.write(to: url)
        let read = try EventStore.readExport(url)
        #expect(read.events.map(\.id) == ["a"])
        #expect(read.unreadable.count == 1)
        #expect(read.unreadable.first?.reason.contains("第 3 行") == true)
    }

    @Test("读不出的行(body 不是合法 JSON):带序号报出、跳过,其余照常")
    func unreadableRowSkipped() throws {
        let url = tempURL()
        let store = try EventStore(url: url)
        for id in ["a", "b", "c"] { _ = try append(store, id) }
        let raw = try DatabaseQueue(path: url.path)
        try raw.write { try $0.execute(sql: "UPDATE event SET body = 'not json' WHERE seq = 2") }
        let result = try store.events(in: 1...3)
        #expect(result.events.map(\.seq) == [1, 3])
        #expect(result.unreadable.map(\.seq) == [2])
        #expect(result.unreadable.first?.reason.contains("第 2 条") == true)
    }
}

import Foundation
import Testing
@testable import SessionCore

// 写得慢的报告(ADR-0024 4.7 第 8 条的「计时」在新落盘路径上):一批事件从进缓冲(直接追加的:排进变更链)
// 到落盘超过 100 ms 才报,一行写明哪几条、等了多久、等在开始写之前还是写盘本身。
// 钟与窗口调度器都是手动的(调度器是持久化测试台里那一个),不真等。

@Suite("落盘计时的报告", .timeLimit(.minutes(1)))
struct SessionWriteTimingTests {
    /// 可手拨的钟:只推进读数。窗口调度器是手动的,不该有人真等
    private final class SettableClock: ProjectionCacheClock, @unchecked Sendable {
        private let lock = NSLock()
        private var nowMs: Int64 = 10_000

        func nowMilliseconds() -> Int64 { lock.withLock { nowMs } }
        func advance(_ ms: Int64) { lock.withLock { nowMs += ms } }
        func sleep(untilMilliseconds deadline: Int64) async throws {
            Issue.record("落盘计时的测试不该真等")
        }
    }

    /// 收下来的报告
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        var handler: @Sendable (String) -> Void { { [self] line in lock.withLock { self.lines.append(line) } } }
        func take() -> [String] { lock.withLock { let taken = lines; lines = []; return taken } }
    }

    // MARK: 测试台

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-write-timing-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeEvent(_ seq: Int) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: 42, data: .turnStart(TurnStartData(turn: 0)))
    }

    private func makeHeader() -> SessionHeader {
        SessionHeader(id: "timed", createdAt: 1_000, isSeeded: false)
    }

    private func makeBackend(_ root: URL, clock: SettableClock, reports: Reports, scheduler: VirtualWindowScheduler,
                             appender: (@Sendable (String, Data) async throws -> Void)? = nil) throws -> JSONLSessionPersistence {
        var options = JSONLSessionPersistenceOptions()
        options.windowScheduler = scheduler
        options.writeTiming.clock = clock
        options.writeTiming.report = reports.handler
        if let appender { options.batchAppender = appender }
        return try JSONLSessionPersistence(root: root, options: options)
    }

    // MARK: 进缓冲的事件

    @Test("进缓冲之后等久了才落盘:报一行,写明哪几条、等了多久、等在开始写之前")
    func bufferedWaitIsReported() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SettableClock()
        let reports = Reports()
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, clock: clock, reports: reports, scheduler: scheduler)
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        // 批窗口迟迟没到点:事件在写缓冲里等
        clock.advance(2_100)
        await scheduler.fireFirst()
        let lines = reports.take()
        #expect(lines.count == 1)
        #expect(lines.first?.contains("会话 timed 的事件 #0-#0(1 条)等了 2100 ms 才落盘") == true)
        #expect(lines.first?.contains("最久的那条 2100 ms 后才开始写,写盘用了 0 ms") == true)
        try await handle.flush()
        try await handle.close()
    }

    @Test("一批里最早到的那条说了算:后来的不抬高等待,报的范围从它到这一批的最后一条")
    func batchIsMeasuredFromItsOldestEvent() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SettableClock()
        let reports = Reports()
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, clock: clock, reports: reports, scheduler: scheduler)
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        clock.advance(150)
        handle.enqueueLive(makeEvent(1)) { _ in Issue.record("不该有后台失败") }
        clock.advance(150)
        await scheduler.fireFirst()
        let lines = reports.take()
        #expect(lines.count == 1)
        #expect(lines.first?.contains("#0-#1(2 条)等了 300 ms 才落盘") == true)
        try await handle.flush()
        try await handle.close()
    }

    @Test("没超过 100 ms 不报;刚好 100 ms 也不报")
    func fastWritesAreSilent() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SettableClock()
        let reports = Reports()
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, clock: clock, reports: reports, scheduler: scheduler)
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        clock.advance(100)
        await scheduler.fireFirst()
        #expect(reports.take().isEmpty)
        try await handle.flush()
        try await handle.close()
    }

    @Test("写失败放回缓冲的那批:修好后落盘,仍从最初进缓冲的时刻量起")
    func putBackBatchKeepsItsOriginalTime() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SettableClock()
        let reports = Reports()
        let scheduler = VirtualWindowScheduler()
        let flaky = FlakyAppender()
        let backend = try makeBackend(root, clock: clock, reports: reports, scheduler: scheduler,
                                      appender: { try await flaky.append($0, $1) })
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        // 先物化:之后批次的追加才走注入的原语
        try await handle.append([makeEvent(0)])
        #expect(reports.take().isEmpty)
        flaky.isFailing = true
        handle.enqueueLive(makeEvent(1)) { _ in }
        await scheduler.fireFirst()
        // 写失败:这批放回缓冲,还没落盘,不报
        #expect(reports.take().isEmpty)
        clock.advance(450)
        flaky.isFailing = false
        try await handle.drainLive()
        let lines = reports.take()
        #expect(lines.count == 1)
        #expect(lines.first?.contains("#1-#1(1 条)等了 450 ms 才落盘") == true)
        try await handle.flush()
        try await handle.close()
    }

    // MARK: 直接追加的事件

    @Test("直接追加:从排进变更链量起;写盘本身慢也报,写盘用了多久单独写明")
    func directAppendMeasuresTheWriteItself() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = SettableClock()
        let reports = Reports()
        let scheduler = VirtualWindowScheduler()
        // 落盘原语一调用就过去 300 ms(盘慢)
        let backend = try makeBackend(root, clock: clock, reports: reports, scheduler: scheduler, appender: { path, content in
            clock.advance(300)
            try Posix.appendDurable(path, content)
        })
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        // 首次追加连同会话头一起物化,不走注入的原语:快,不报
        try await handle.append([makeEvent(0)])
        #expect(reports.take().isEmpty)
        try await handle.append([makeEvent(1), makeEvent(2)])
        let lines = reports.take()
        #expect(lines.count == 1)
        #expect(lines.first?.contains("#1-#2(2 条)等了 300 ms 才落盘") == true)
        #expect(lines.first?.contains("最久的那条 0 ms 后才开始写,写盘用了 300 ms") == true)
        try await handle.flush()
        try await handle.close()
    }

    @Test("没接报告的地方(转换器那样用缺省选项):计时什么都不做,照常落盘")
    func silentWithoutAReportHandler() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        var options = JSONLSessionPersistenceOptions()
        options.windowScheduler = scheduler
        let backend = try JSONLSessionPersistence(root: root, options: options)
        let handle = try await backend.create(header: makeHeader(), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        await scheduler.fireFirst()
        try await handle.flush()
        let stored = try await handle.read(offset: nil, length: nil).map(\.seq.value)
        #expect(stored == [0])
        try await handle.close()
    }
}

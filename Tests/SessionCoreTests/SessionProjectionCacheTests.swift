import Foundation
import Testing
import TestWaits
@testable import SessionCore

// 投影缓存:对照 DSH session/session-projection-cache/src/index.ts、spec.ts 与
// packages/storage/storage-json 的 per-record 布局(目录布局、文件名、原子写)。
// 写策略(三个强制点 + 条数/间隔节流 + fail-soft)、列举读(身份、水位、零盘读)、
// 冷读垫底(身份与行版本判定、写回)、hydratePrepared 的兜底,逐条覆盖。
// 全部用临时目录,每个测试自己建、自己清;间隔触发用可手拨的钟,不真等。

// MARK: - 测试用的投影与事件

/// cache-test/mark 插件事件上的标记列表(带视图)。DSH 测试的 marksUnit:
/// 状态初始 null,mark 事件换成事件里的列表,其余事件原样返回。
private struct MarksUnit: SessionProjectionWiring {
    typealias State = [String]?
    typealias View = [String]
    static let key = "cache-test/marks"
    static let stateVersion = 1

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State { nil }

    func apply(_ state: State, event: SessionEvent) throws -> State {
        Self.marks(of: event) ?? state
    }

    func view(_ state: State) -> View { state ?? [] }

    static func marks(of event: SessionEvent) -> [String]? {
        guard case .plugin(let record) = event.data, record.type == Self.markType,
              case .object(let payload) = record.data,
              case .array(let items) = payload["marks"] else { return nil }
        return items.compactMap { item in
            if case .string(let text) = item { return text }
            return nil
        }
    }

    static let markType = "cache-test/mark"
}

/// 同形状的第二套标记(带视图),给多行块与水位测试用(DSH 的 secondary-marks)。
private struct SecondaryMarksUnit: SessionProjectionWiring {
    typealias State = [String]?
    typealias View = [String]
    static let key = "cache-test/secondary-marks"
    static let stateVersion = 1

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State { nil }

    func apply(_ state: State, event: SessionEvent) throws -> State {
        MarksUnit.marks(of: event) ?? state
    }

    func view(_ state: State) -> View { state ?? [] }
}

/// 只在主机内的单元:折但不出视图,检查点行照存(DSH 的 secret)。
private struct SecretUnit: SessionProjectionDefinition {
    typealias State = String
    static let key = "cache-test/secret"
    static let stateVersion = 1

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State { "" }

    func apply(_ state: State, event: SessionEvent) throws -> State { state }
}

/// 数事件的单元,apply 带计数器:证明冷读只折缓存水位之后的尾(DSH 的 cache-test/count)。
private final class ApplyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
    func reset() { lock.withLock { count = 0 } }
}

private struct CountingUnit: SessionProjectionDefinition {
    typealias State = Int
    static let key = "cache-test/count"
    static let stateVersion = 1
    let counter: ApplyCounter

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State { 0 }

    func apply(_ state: State, event: SessionEvent) throws -> Int {
        counter.bump()
        return state + 1
    }
}

/// 一条 cache-test/mark 事件(手工构造,冷读的日志用)。
private func markEvent(seq: Int, _ marks: [String]) -> SessionEvent {
    SessionEvent(seq: SessionSeq(unvalidated: seq), time: 0,
                 data: .plugin(PluginRecord(type: MarksUnit.markType,
                                            data: .object(["marks": .array(marks.map { .string($0) })]))))
}

@discardableResult
private func appendMark(_ log: SessionLog, _ marks: [String]) throws -> SessionEvent {
    try log.append(.plugin(PluginRecord(type: MarksUnit.markType,
                                        data: .object(["marks": .array(marks.map { .string($0) })]))))
}

// MARK: - 测试脚手架

/// 可手拨的测试钟:推进单调毫秒读数并唤醒到点的等待者;不真等节流窗口。
private final class ManualClock: ProjectionCacheClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nowMs: Int64 = 0
    private var waiters: [(deadline: Int64, continuation: CheckedContinuation<Void, any Error>)] = []

    func nowMilliseconds() -> Int64 { lock.withLock { nowMs } }

    func sleep(untilMilliseconds deadline: Int64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let resumeNow = lock.withLock {
                if nowMs >= deadline { return true }
                waiters.append((deadline, continuation))
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// 推进读数并在锁外恢复到点的等待者(恢复体可能再进钟,锁外恢复避免死锁)。
    func advance(by milliseconds: Int64) {
        let due: [CheckedContinuation<Void, any Error>] = lock.withLock {
            nowMs += milliseconds
            var ready: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                if waiter.deadline <= nowMs {
                    ready.append(waiter.continuation)
                    return true
                }
                return false
            }
            return ready
        }
        for continuation in due { continuation.resume() }
    }
}

/// 警告收集板:断言 fail-soft 的告警到了口子上。
private final class WarningLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ message: String) { lock.withLock { items.append(message) } }
    func contains(_ fragment: String) -> Bool { lock.withLock { items.contains { $0.contains(fragment) } } }
}

private struct World {
    let root: URL
    let store: SessionStore
    let registry: SessionProjectionRegistry
    let cache: SessionProjectionCache
    let clock: ManualClock
    let warnings: WarningLog
}

/// 一套 store + 登记处 + 缓存,默认间隔一小时:写策略测试里只有强制点与条数阈值会写。
private func makeWorld(writeEveryEvents: Int = 200,
                       writeIntervalMilliseconds: Int64 = 3_600_000,
                       root: URL? = nil) throws -> World {
    let dir = root ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = SessionStore()
    let registry = SessionProjectionRegistry(store: store)
    let warnings = WarningLog()
    let clock = ManualClock()
    let cache = try SessionProjectionCache(registry: registry, store: store, root: dir,
                                           writeEveryEvents: writeEveryEvents,
                                           writeIntervalMilliseconds: writeIntervalMilliseconds,
                                           clock: clock,
                                           warningHandler: { warnings.add($0) })
    _ = try registry.register(MarksUnit())
    return World(root: dir, store: store, registry: registry, cache: cache, clock: clock, warnings: warnings)
}

private func removeWorld(_ world: World) {
    try? FileManager.default.removeItem(at: world.root)
}

/// 一场会话的文档路径:`<root>/session_projcache/sessions/<id>.json`。
private func recordPath(_ root: URL, _ id: SessionId) -> URL {
    root.appendingPathComponent("session_projcache", isDirectory: true)
        .appendingPathComponent("sessions", isDirectory: true)
        .appendingPathComponent("\(id).json")
}

/// 预置一份存量文档(缓存构造之前落盘,装载时进内存表)。
private func seedRecord(_ root: URL,
                        _ id: SessionId,
                        rows: [String: ProjectionCacheRow],
                        identity: ProjectionCacheIdentity? = nil,
                        documentVersion: Int = 1) throws {
    let resolved = identity ?? ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 0,
                                                       isSeeded: false, inheritedEventCount: 0)
    let document = ProjectionCacheDocument(version: documentVersion,
                                           record: ProjectionCacheRecord(identity: resolved, rows: rows))
    try FileManager.default.createDirectory(at: recordPath(root, id).deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try JSONEncoder().encode(document).write(to: recordPath(root, id))
}

/// 预置一份原文文本(坏 JSON、手工形状的文档用)。
private func seedRaw(_ root: URL, _ id: SessionId, _ text: String) throws {
    try FileManager.default.createDirectory(at: recordPath(root, id).deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data(text.utf8).write(to: recordPath(root, id))
}

/// 盘上的一份存量记录;读不出(缺文件、坏 JSON)返回 nil。
private func storedRecord(_ root: URL, _ id: SessionId) -> ProjectionCacheRecord? {
    guard let data = FileManager.default.contents(atPath: recordPath(root, id).path),
          let document = try? JSONDecoder().decode(ProjectionCacheDocument.self, from: data) else { return nil }
    return document.record
}

/// 轮询等一个后台落盘的条件成立(写是 fire-and-forget 的);超时返回 false 并记一条失败(记在调用处),不静默漏判。
private func waitFor(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
    await TestWaits.until(sourceLocation: sourceLocation, condition)
}

/// 列举读用的会话头(DSH 测试的 headerOf)。
private func headerOf(_ id: SessionId, createdAt: Int64 = 0, cwd: String? = nil, isSeeded: Bool = false) -> SessionHeader {
    SessionHeader(version: SESSION_FORMAT_VERSION, id: id, createdAt: createdAt, cwd: cwd, isSeeded: isSeeded)
}

private func cacheRows(_ rows: ProjectionCheckpoint) -> [String: ProjectionCacheRow] {
    rows.mapValues { ProjectionCacheRow(ver: $0.ver, seq: $0.seq, val: $0.val) }
}

// MARK: - 写策略

@Suite("投影缓存写策略", .timeLimit(.minutes(1)))
struct ProjectionCacheWriteTests {
    @Test("建会话即落一份空检查点,目录 0700 文件 0600")
    func creationWritesEmptyCheckpoint() async throws {
        let world = try makeWorld()
        defer { removeWorld(world) }
        let session = try world.store.create("s1")
        #expect(await waitFor { storedRecord(world.root, "s1") != nil })
        let record = storedRecord(world.root, "s1")
        #expect(record?.rows["cache-test/marks"] == ProjectionCacheRow(ver: 1, seq: -1, val: .null))
        #expect(record?.identity.formatVersion == SESSION_FORMAT_VERSION)
        #expect(record?.identity.createdAt == session.header.createdAt)
        #expect(record?.identity.isSeeded == false)
        #expect(record?.identity.inheritedEventCount == 0)
        let filePermissions = try FileManager.default.attributesOfItem(atPath: recordPath(world.root, "s1").path)[.posixPermissions] as? UInt
        #expect(filePermissions == 0o600)
        let directory = recordPath(world.root, "s1").deletingLastPathComponent()
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? UInt
        #expect(directoryPermissions == 0o700)
    }

    @Test("turn/end 强制落盘,行与当场检查点逐行相同")
    func turnEndWritesMandatoryCheckpoint() async throws {
        let world = try makeWorld()
        defer { removeWorld(world) }
        let session = try world.store.create("turn-end")
        #expect(await waitFor { storedRecord(world.root, "turn-end") != nil })
        // 建会话切口里 mark 还没折进来(seq -1):间隔窗口不可能替它写,条数也远没凑满。
        let mark = try appendMark(session, ["a"])
        #expect(storedRecord(world.root, "turn-end")?.rows["cache-test/marks"]?.seq == -1)
        // turn/end 是强制点:不等节流窗口,折进 mark 的那一份当场落盘。
        let end = try appendTurnEnd(session, turn: 1)
        #expect(await waitFor {
            let row = storedRecord(world.root, "turn-end")?.rows["cache-test/marks"]
            return row?.val == .array([.string("a")]) && row?.seq == end.seq.value
        })
        // 文档里的整份行与当场 registry.checkpoint(session) 逐行相同。
        let live = try world.registry.checkpoint(session)
        #expect(storedRecord(world.root, "turn-end")?.rows == cacheRows(live))
        #expect(mark.seq.value == 0)
    }

    @Test("条数阈值到了就落盘")
    func countThresholdFlushes() async throws {
        let world = try makeWorld(writeEveryEvents: 3)
        defer { removeWorld(world) }
        let session = try world.store.create("count")
        #expect(await waitFor { storedRecord(world.root, "count") != nil })
        // 建会话切口仍是空的:前两条 mark 在凑数,第三条踩到阈值。
        try appendMark(session, ["1"])
        try appendMark(session, ["2"])
        #expect(storedRecord(world.root, "count")?.rows["cache-test/marks"]?.seq == -1)
        try appendMark(session, ["3"])
        #expect(await waitFor {
            storedRecord(world.root, "count")?.rows["cache-test/marks"]?.val == .array([.string("3")])
        })
    }

    @Test("间隔窗口没到不写,到期就写")
    func intervalFlushesAfterWindow() async throws {
        let world = try makeWorld(writeIntervalMilliseconds: 20)
        defer { removeWorld(world) }
        let session = try world.store.create("interval")
        #expect(await waitFor { storedRecord(world.root, "interval") != nil })
        try appendMark(session, ["slow"])
        // 手拨钟推 19 毫秒:窗口还差 1 毫秒,确定性没有写。
        world.clock.advance(by: 19)
        #expect(storedRecord(world.root, "interval")?.rows["cache-test/marks"]?.seq == -1)
        world.clock.advance(by: 1)
        #expect(await waitFor {
            storedRecord(world.root, "interval")?.rows["cache-test/marks"]?.val == .array([.string("slow")])
        })
    }

    @Test("会话处置时最后一次落盘")
    func disposalWritesFinalCheckpoint() async throws {
        let world = try makeWorld()
        defer { removeWorld(world) }
        _ = try world.store.create("detach")
        #expect(await waitFor { storedRecord(world.root, "detach") != nil })
        let session = world.store.get("detach")
        #expect(session != nil)
        try appendMark(session!, ["live"])
        world.store.remove("detach")
        #expect(await waitFor {
            storedRecord(world.root, "detach")?.rows["cache-test/marks"]?.val == .array([.string("live")])
        })
    }

    @Test("写失败被兜住:发警告、不留记录、事件路径无恙,下一次写自愈")
    func failedWriteIsContainedAndSelfHeals() async throws {
        let world = try makeWorld()
        defer { removeWorld(world) }
        // 文档该落的位置摆一个目录,原子替换的 rename 必败——连建会话的写一起失败。
        let blocker = recordPath(world.root, "fail-soft")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let session = try world.store.create("fail-soft")
        try appendMark(session, ["x"])
        try appendTurnEnd(session, turn: 1)
        #expect(await waitFor { world.warnings.contains("turn/end write for \"fail-soft\" failed") })
        #expect(world.warnings.contains("create write for \"fail-soft\" failed"))
        #expect(storedRecord(world.root, "fail-soft") == nil)
        // 障碍清掉后,下一个强制点自愈。
        try FileManager.default.removeItem(at: blocker)
        try appendMark(session, ["y"])
        try appendTurnEnd(session, turn: 2)
        #expect(await waitFor {
            storedRecord(world.root, "fail-soft")?.rows["cache-test/marks"]?.val == .array([.string("y")])
        })
    }

    @Test("状态没变的事件也推进脏计数(DSH:每条已提交事件都算)")
    func stateUnchangedEventsAdvanceDirtyCount() async throws {
        // marks 单元对轮与步的事件原样返回状态;两条这样的事件仍要凑满阈值触发写。
        let world = try makeWorld(writeEveryEvents: 2)
        defer { removeWorld(world) }
        let session = try world.store.create("dirty")
        #expect(await waitFor { storedRecord(world.root, "dirty") != nil })
        try appendTurnStart(session, turn: 1)
        try appendStepStart(session, turn: 1, step: 0)
        #expect(await waitFor {
            storedRecord(world.root, "dirty")?.rows["cache-test/marks"]?.seq == 1
        })
    }
}

// MARK: - 列举读

@Suite("投影缓存列举读", .timeLimit(.minutes(1)))
struct ProjectionCacheListingTests {
    @Test("身份对上就整块服务,水位是被服务行的最低者")
    func servesBlockAtLowestServedWatermark() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "watermark-lower", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("primary")])),
            "cache-test/secondary-marks": ProjectionCacheRow(ver: 1, seq: 2, val: .array([.string("secondary")])),
        ])
        try seedRecord(root, "watermark-higher", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("primary")])),
            "cache-test/secondary-marks": ProjectionCacheRow(ver: 1, seq: 6, val: .array([.string("secondary")])),
        ])
        try seedRecord(root, "before-first-event", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: -1, val: .null),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        _ = try world.registry.register(SecondaryMarksUnit())

        // 块的水位是每个被服务值都至少折过的事件:两行取低的那行。
        let lower = world.cache.cachedSnapshot(headerOf("watermark-lower"))
        #expect(lower?.asOfSeq == 2)
        #expect(lower?.values == [
            "cache-test/marks": .array([.string("primary")]),
            "cache-test/secondary-marks": .array([.string("secondary")]),
        ])
        let higher = world.cache.cachedSnapshot(headerOf("watermark-higher"))
        #expect(higher?.asOfSeq == 4)
        // 建会话切口:空日志的检查点在首条事件之前的游标上。
        let empty = world.cache.cachedSnapshot(headerOf("before-first-event"))
        #expect(empty == ProjectionSnapshot(asOfSeq: -1, values: ["cache-test/marks": .array([])]))
    }

    @Test("列举只凭会话头对身份,读内存不碰盘")
    func listingUsesHeaderOnlyAndMemoryTable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "listed", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("t")])),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        // 匹配的头:存量行自己的水位上整块服务。
        #expect(world.cache.cachedSnapshot(headerOf("listed"))?.values["cache-test/marks"] == .array([.string("t")]))
        // 重建的同 id(创建时刻不同)是另一条生命周期:无块。未知 id:无块。
        #expect(world.cache.cachedSnapshot(headerOf("listed", createdAt: 777)) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("never-cached")) == nil)
        // 列举的块来自内存表:盘上的文档删了照样服务,零盘读。
        try FileManager.default.removeItem(at: recordPath(root, "listed"))
        #expect(world.cache.cachedSnapshot(headerOf("listed"))?.values["cache-test/marks"] == .array([.string("t")]))
    }

    @Test("cwd 也绑身份:对上就服务,挪了地方不服务")
    func cwdBindsIdentity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "homed", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 2, val: .array([.string("w")])),
        ], identity: ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 0,
                                             cwd: "/work", isSeeded: false, inheritedEventCount: 0))
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        #expect(world.cache.cachedSnapshot(headerOf("homed", cwd: "/work"))?.values["cache-test/marks"] == .array([.string("w")]))
        #expect(world.cache.cachedSnapshot(headerOf("homed", cwd: "/elsewhere")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("homed")) == nil)
    }

    @Test("ver 不匹配的行读时丢弃,全不匹配就没有块")
    func versionMismatchedRowsAreDiscarded() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "row-stale", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 99, seq: 4, val: .array([.string("old")])),
            "cache-test/secret": ProjectionCacheRow(ver: 1, seq: 4, val: .string("private prompt text")),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        _ = try world.registry.register(SecretUnit())
        // marks 行 ver 99 与活单元的 stateVersion 1 不一致:丢弃,没有可用行就不出块。
        #expect(world.cache.cachedSnapshot(headerOf("row-stale")) == nil)
    }

    @Test("主机内单元的行不进视图,键选择生效")
    func hostOnlyRowsStayOutOfViews() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "host-state", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("wire")])),
            "cache-test/secret": ProjectionCacheRow(ver: 1, seq: 4, val: .string("private prompt text")),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        _ = try world.registry.register(SecretUnit())
        let block = world.cache.cachedSnapshot(headerOf("host-state"))
        #expect(block == ProjectionSnapshot(asOfSeq: 4, values: ["cache-test/marks": .array([.string("wire")])]))
        // 键选择:只看被选的行,水位跟着被服务行走。
        let selected = world.cache.cachedSnapshot(headerOf("host-state"), keys: ["cache-test/marks"])
        #expect(selected == ProjectionSnapshot(asOfSeq: 4, values: ["cache-test/marks": .array([.string("wire")])]))
    }

    @Test("没有 formatVersion 的记录不可用")
    func recordWithoutFormatVersionIsUnusable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 手工形状:身份里缺 formatVersion(先于格式代字段的准入记录的形状)。
        try seedRaw(root, "pre-format-identity", """
        {"version":1,"record":{"identity":{"createdAt":0,"isSeeded":false,"inheritedEventCount":0},
        "rows":{"cache-test/marks":{"ver":1,"seq":4,"val":["unbound"]}}}}
        """)
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        #expect(world.cache.cachedSnapshot(headerOf("pre-format-identity")) == nil)
    }

    @Test("坏 JSON 与未接受的版本戳都读作不存在,坏记录挪备份")
    func foreignDocumentsReadAsAbsent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRaw(root, "malformed", "not json at all")
        // 版本戳 2 既不是当前也不在可接受集里:文档丢弃不迁移,文件留在盘上。
        try seedRecord(root, "all-stale", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("old")])),
        ], documentVersion: 2)
        // 行值域过不了的记录:挪出可读集作备份,本场会话按未缓存服务。
        try seedRecord(root, "invalid", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: -5, val: .null),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        #expect(world.cache.cachedSnapshot(headerOf("malformed")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("all-stale")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("invalid")) == nil)
        #expect(FileManager.default.fileExists(atPath: recordPath(root, "all-stale").path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: recordPath(root, "invalid").deletingLastPathComponent().path)
        #expect(siblings.contains { $0.hasPrefix("invalid.json.bak.") })
        #expect(!siblings.contains("invalid.json"))
        #expect(world.warnings.contains("moved to"))
    }
}

// MARK: - 冷读

@Suite("投影缓存冷读", .timeLimit(.minutes(1)))
struct ProjectionCacheColdReadTests {
    /// 五条 mark 的日志:seq 0..4 各一条。
    private func fiveMarkLog() -> [SessionEvent] {
        (0..<5).map { seq in markEvent(seq: seq, ["m\(seq)"]) }
    }

    @Test("冷读从缓存垫底只折尾部,结果与从头折逐项相等,刷新行写回")
    func coldReadSeedsFromCacheAndEqualsFullFold() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 缓存行盖到 seq 2:marks 是前三条折出的列表,count 是 3。
        try seedRecord(root, "cold-snap", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 2, val: .array([.string("m0"), .string("m1"), .string("m2")])),
            "cache-test/count": ProjectionCacheRow(ver: 1, seq: 2, val: .number(3)),
        ], identity: ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 9,
                                             isSeeded: false, inheritedEventCount: 0))
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let counter = ApplyCounter()
        _ = try world.registry.register(CountingUnit(counter: counter))
        let meta = headerOf("cold-snap", createdAt: 9)
        let events = fiveMarkLog()

        // 基线:不用缓存从头折,五条全部过 apply。
        counter.reset()
        let full = try world.registry.restore([:], events: events,
                                              baseSeq: SessionLogOffset(unvalidated: 0),
                                              header: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        #expect(counter.value == 5)
        // 梯级:从 restoreFloor 给的起点读尾,只折 seq 3、4 两条。
        counter.reset()
        let cached = try world.cache.coldSnapshot(meta: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                  readTail: { from in Array(events[from.value...]) })
        #expect(counter.value == 2)
        #expect(cached == full.snapshot)
        #expect(cached.asOfSeq == 4)
        // 刷新出的检查点写回(fire-and-forget):盘上的行推进到日志尾。
        #expect(await waitFor {
            storedRecord(root, "cold-snap")?.rows["cache-test/count"]?.seq == 4
                && storedRecord(root, "cold-snap")?.rows["cache-test/count"]?.val == .number(5)
        })
    }

    @Test("没有缓存行时从初态折整段,第一次冷读造出行")
    func coldReadWithoutRowFoldsFromScratch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let meta = headerOf("cold-fresh", createdAt: 10)
        let events = fiveMarkLog()
        let cached = try world.cache.coldSnapshot(meta: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                  readTail: { from in Array(events[from.value...]) })
        #expect(cached.asOfSeq == 4)
        #expect(await waitFor {
            storedRecord(root, "cold-fresh")?.rows["cache-test/marks"]?.seq == 4
        })
    }

    @Test("身份不匹配的记录不给折叠垫底,同 id 不同切点重折整段")
    func identityMismatchRefusesToSeed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 同 id、同格式代,但切点是 2:一份种下的行,一份另一个切点的调用方。
        try seedRecord(root, "cut-identity", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 1, val: .array([.string("seed")])),
        ], identity: ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 0,
                                             isSeeded: true, inheritedEventCount: 2))
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let seededHeader = headerOf("cut-identity", isSeeded: true)
        // 日志两条:turn/start、mark。行盖到 seq 1。
        let turnStart = SessionEvent(seq: SessionSeq(unvalidated: 0), time: 0,
                                     data: .turnStart(TurnStartData(turn: 1)))
        let log = [turnStart, markEvent(seq: 1, ["logged"])]
        // 列举面只凭头:切点不在头能作证的身份里,生命周期的其他字段对上就服务。
        #expect(world.cache.cachedSnapshot(seededHeader)?.values["cache-test/marks"] == .array([.string("seed")]))
        // 未分叉的头指认另一条生命周期:无块。
        #expect(world.cache.cachedSnapshot(headerOf("cut-identity")) == nil)
        // 折叠面扣精确切点:切点对上,行垫底,折出种下的值。
        let withCut = try world.cache.coldSnapshot(meta: seededHeader,
                                                   inheritedEventCount: SessionLogOffset(unvalidated: 2),
                                                   readTail: { from in Array(log.dropFirst(from.value)) })
        #expect(withCut.values["cache-test/marks"] == .array([.string("seed")]))
        // 另一个切点:记录不肯垫底,整段重折,折出日志自己的值。
        let otherCut = try world.cache.coldSnapshot(meta: seededHeader,
                                                    inheritedEventCount: SessionLogOffset(unvalidated: 1),
                                                    readTail: { from in Array(log.dropFirst(from.value)) })
        #expect(otherCut.values["cache-test/marks"] == .array([.string("logged")]))
        // 未分叉的头配非零切点:身份本身造不出来,当场拒绝。
        #expect(throws: Error.self) {
            _ = try world.cache.coldSnapshot(meta: headerOf("cut-identity"),
                                             inheritedEventCount: SessionLogOffset(unvalidated: 1),
                                             readTail: { _ in [] })
        }
    }

    @Test("冷读写回失败只发警告,冷读本身不抛")
    func coldWriteBackIsFailSoft() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let blocker = recordPath(root, "cold-fail")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let snapshot = try world.cache.coldSnapshot(meta: headerOf("cold-fail"),
                                                    inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                    readTail: { _ in [] })
        #expect(snapshot.asOfSeq == -1)
        #expect(await waitFor { world.warnings.contains("cold-read write-back for \"cold-fail\" failed") })
    }
}

// MARK: - hydratePrepared

@Suite("投影缓存备好会话的装格", .timeLimit(.minutes(1)))
struct ProjectionCacheHydrateTests {
    @Test("匹配行装格,坏行与缺行从精确日志重折,装格不写检查点")
    func hydrateSeedsFromMatchingRowAndFallsBack() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try seedRecord(root, "prepared-seeded", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 0, val: .array([.string("cached")])),
        ])
        try seedRecord(root, "prepared-fallback", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 0, val: .string("malformed")),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }

        func preparedSession(_ id: SessionId) throws -> (SessionLog, [SessionEvent]) {
            let events = [markEvent(seq: 0, ["fresh"])]
            let session = try SessionLog(id: id, seed: events, header: headerOf(id),
                                         inheritedEventCount: SessionLogOffset(unvalidated: 0))
            return (session, events)
        }
        // 匹配行:装格直接出种下的值,不再折精确日志。
        let (seeded, seededEvents) = try preparedSession("prepared-seeded")
        #expect(try world.cache.hydratePrepared(seeded, events: seededEvents).values["cache-test/marks"]
            == .array([.string("cached")]))
        // 行的形状过不了模式校验:从精确日志重折,有效的会话照样读得出来。
        let (fallback, fallbackEvents) = try preparedSession("prepared-fallback")
        #expect(try world.cache.hydratePrepared(fallback, events: fallbackEvents).values["cache-test/marks"]
            == .array([.string("fresh")]))
        // 没有行:从初态折精确日志。
        let (bare, bareEvents) = try preparedSession("prepared-bare")
        #expect(try world.cache.hydratePrepared(bare, events: bareEvents).values["cache-test/marks"]
            == .array([.string("fresh")]))
        // 逻辑观测可能含未落盘的恢复事件,装格不写检查点:盘上的行原样未动。
        #expect(storedRecord(root, "prepared-seeded")?.rows["cache-test/marks"]?.val == .array([.string("cached")]))
    }
}

// MARK: - 评审修复

@Suite("评审修复:投影缓存", .timeLimit(.minutes(1)))
struct ProjectionCacheReviewFixTests {
    @Test("坏掉的版本戳(超出整数范围、无穷、小数)读作不存在,不让进程崩")
    func brokenVersionStampsReadAsAbsent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = "\"record\":{\"identity\":{\"formatVersion\":1,\"createdAt\":0,\"isSeeded\":false,\"inheritedEventCount\":0},\"rows\":{\"cache-test/marks\":{\"ver\":1,\"seq\":4,\"val\":[\"nope\"]}}}"
        try seedRaw(root, "huge-stamp", "{\"version\":1e19,\(record)}")
        try seedRaw(root, "infinite-stamp", "{\"version\":1e999,\(record)}")
        try seedRaw(root, "fraction-stamp", "{\"version\":1.5,\(record)}")
        // 构造缓存时就会装载这些文档:走到这里进程还活着。
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        #expect(world.cache.cachedSnapshot(headerOf("huge-stamp")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("infinite-stamp")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("fraction-stamp")) == nil)
    }

    @Test("身份里的格式代或切点是负数:记录过不了模式,挪备份并告警")
    func negativeIdentityFieldsAreRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = ["cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("x")]))]
        try seedRecord(root, "negative-format", rows: rows,
                       identity: ProjectionCacheIdentity(formatVersion: -1, createdAt: 0, isSeeded: false, inheritedEventCount: 0))
        try seedRecord(root, "negative-cut", rows: rows,
                       identity: ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 0,
                                                         isSeeded: true, inheritedEventCount: -3))
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        #expect(world.cache.cachedSnapshot(headerOf("negative-format")) == nil)
        #expect(world.cache.cachedSnapshot(headerOf("negative-cut", isSeeded: true)) == nil)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: recordPath(root, "negative-format").deletingLastPathComponent().path)
        #expect(siblings.contains { $0.hasPrefix("negative-format.json.bak.") })
        #expect(siblings.contains { $0.hasPrefix("negative-cut.json.bak.") })
        #expect(world.warnings.contains("moved to"))
    }

    @Test("日志缩水到缓存水位之下:冷读从头整段重读、自愈,并把行写回到日志尾")
    func coldReadHealsWhenLogShrankBelowRows() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 缓存行盖到 seq 4,存量日志却只剩两条。
        try seedRecord(root, "shrunken", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 4, val: .array([.string("m0"), .string("m1"), .string("m2"), .string("m3"), .string("m4")])),
            "cache-test/count": ProjectionCacheRow(ver: 1, seq: 4, val: .number(5)),
        ], identity: ProjectionCacheIdentity(formatVersion: SESSION_FORMAT_VERSION, createdAt: 9,
                                             isSeeded: false, inheritedEventCount: 0))
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let counter = ApplyCounter()
        _ = try world.registry.register(CountingUnit(counter: counter))
        let meta = headerOf("shrunken", createdAt: 9)
        let events = (0..<2).map { markEvent(seq: $0, ["m\($0)"]) }
        let full = try world.registry.restore([:], events: events,
                                              baseSeq: SessionLogOffset(unvalidated: 0),
                                              header: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        counter.reset()
        let cached = try world.cache.coldSnapshot(meta: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                  readTail: { from in Array(events.dropFirst(from.value)) })
        #expect(cached == full.snapshot)
        #expect(cached.asOfSeq == 1)
        // 两行都越过了日志尾:都从初态整段重折,不是拿 5 当起点。
        #expect(counter.value == 2)
        // 领先的坏行被刷新成日志尾的行。
        #expect(await waitFor {
            storedRecord(root, "shrunken")?.rows["cache-test/marks"]?.seq == 1
                && storedRecord(root, "shrunken")?.rows["cache-test/count"]?.seq == 1
                && storedRecord(root, "shrunken")?.rows["cache-test/count"]?.val == .number(2)
        })
    }

    @Test("缓存里只有一部分投影的行:冷读结果与从头折逐项相等")
    func coldReadWithPartialRowsEqualsFullFold() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 只有 marks 的行,没有 count 的行。
        try seedRecord(root, "partial-rows", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 1, seq: 2, val: .array([.string("m0"), .string("m1"), .string("m2")])),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let counter = ApplyCounter()
        _ = try world.registry.register(CountingUnit(counter: counter))
        let meta = headerOf("partial-rows")
        let events = (0..<5).map { markEvent(seq: $0, ["m\($0)"]) }
        let full = try world.registry.restore([:], events: events,
                                              baseSeq: SessionLogOffset(unvalidated: 0),
                                              header: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        counter.reset()
        let cached = try world.cache.coldSnapshot(meta: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                  readTail: { from in Array(events.dropFirst(from.value)) })
        #expect(cached == full.snapshot)
        // 缺行的单元从初态折整段。
        #expect(counter.value == 5)
    }

    @Test("某个投影的版本号变了:它的行丢弃、从初态整段折,结果与从头折逐项相等")
    func coldReadWithVersionMismatchEqualsFullFold() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-projcache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // marks 的行是旧版本号折出的,count 的行版本对得上。
        try seedRecord(root, "stale-version", rows: [
            "cache-test/marks": ProjectionCacheRow(ver: 99, seq: 2, val: .array([.string("stale")])),
            "cache-test/count": ProjectionCacheRow(ver: 1, seq: 2, val: .number(3)),
        ])
        let world = try makeWorld(root: root)
        defer { removeWorld(world) }
        let counter = ApplyCounter()
        _ = try world.registry.register(CountingUnit(counter: counter))
        let meta = headerOf("stale-version")
        let events = (0..<5).map { markEvent(seq: $0, ["m\($0)"]) }
        let full = try world.registry.restore([:], events: events,
                                              baseSeq: SessionLogOffset(unvalidated: 0),
                                              header: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        counter.reset()
        let cached = try world.cache.coldSnapshot(meta: meta, inheritedEventCount: SessionLogOffset(unvalidated: 0),
                                                  readTail: { from in Array(events.dropFirst(from.value)) })
        #expect(cached == full.snapshot)
        // 版本对得上的行照常垫底,只折尾巴两条;marks 是最后一条 mark 事件的列表。
        #expect(counter.value == 2)
        #expect(cached.values["cache-test/marks"] == .array([.string("m4")]))
    }

    @Test("脏簿记按会话对象记:同 id 重建后,旧会话晚到的写不清新会话的计时器")
    func dirtyBookkeepingIsKeyedBySessionObject() async throws {
        let world = try makeWorld()
        defer { removeWorld(world) }
        let first = try world.store.create("s1")
        try appendMark(first, ["old"])
        world.store.remove("s1")
        // 旧会话的收尾写落定:盘上是旧会话的行。
        #expect(await waitFor { storedRecord(world.root, "s1")?.rows["cache-test/marks"]?.val == .array([.string("old")]) })
        let second = try world.store.create("s1")
        // 新会话的首次写落定:空日志,行水位 -1。
        #expect(await waitFor { storedRecord(world.root, "s1")?.rows["cache-test/marks"]?.seq == -1 })
        try appendMark(second, ["new"])
        // 旧会话对象晚到的一次写(收尾写排在后台任务里时就可能这么晚)。
        try await world.cache.write(first)
        #expect(storedRecord(world.root, "s1")?.rows["cache-test/marks"]?.val == .array([.string("old")]))
        // 新会话的间隔计时器没被它撤掉:到点照常落新会话的行。
        world.clock.advance(by: 3_600_000)
        #expect(await waitFor { storedRecord(world.root, "s1")?.rows["cache-test/marks"]?.val == .array([.string("new")]) })
    }
}

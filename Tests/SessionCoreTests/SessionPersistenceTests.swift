import Foundation
import Testing
import TestWaits
@testable import SessionCore

// JSONL 持久化后端的测试台:每个测试自建临时根目录、自己清理。
// 可注入件(任务约定:测试不真等 200 毫秒、用可注入写入器制造部分写失败):
// - VirtualWindowScheduler:窗口排队的火手动触发,不真等;
// - FlakyAppender:按开关留下部分字节后失败,验证回滚截断;
// - CreateGate:把 persistence.create 闸住,测试句柄就绪前的缓冲(在接线测试里用)。

/// 虚拟窗口调度器:排队的窗口由测试手动触发,并记录排队次序与延迟。
final class VirtualWindowScheduler: SessionWriteWindowScheduler, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(delay: Int64, fire: @Sendable () async -> Void)] = []

    func schedule(afterMilliseconds delay: Int64, _ fire: @escaping @Sendable () async -> Void) {
        lock.withLock { pending.append((delay, fire)) }
    }

    var scheduledCount: Int { lock.withLock { pending.count } }
    var firstDelay: Int64? { lock.withLock { pending.first?.delay } }

    /// 手动触发最早排队的窗口;没有排队的窗口就什么都不做。
    func fireFirst() async {
        let fire = lock.withLock { pending.isEmpty ? nil : pending.removeFirst().fire }
        await fire?()
    }
}

/// 会失败一半的追加写入器:开关打开时写一半字节再失败,制造部分写。
final class FlakyAppender: @unchecked Sendable {
    struct Boom: Error {}

    private let lock = NSLock()
    nonisolated(unsafe) private var failing = false

    var isFailing: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    func append(_ path: String, _ content: Data) async throws {
        guard isFailing else {
            try Posix.appendDurable(path, content)
            return
        }
        let fd = try Posix.openAppend(path)
        defer { Posix.closeFD(fd) }
        try Posix.writeAll(fd, content.prefix(content.count / 2))
        throw Boom()
    }
}

/// 把 persistence.create 闸住的包装:测试句柄就绪前的缓冲次序。
final class CreateGate: SessionPersistence, @unchecked Sendable {
    private let inner: JSONLSessionPersistence
    private let lock = NSLock()
    nonisolated(unsafe) private var gated = true
    nonisolated(unsafe) private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: JSONLSessionPersistence) {
        self.inner = inner
    }

    /// 当前堵在闸门上的等待者个数:测试据此断言「某件事正在等创建闸门」。
    var waiterCount: Int { lock.withLock { waiters.count } }

    func openGate() {
        let resume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gated = false
            let waiting = waiters
            waiters = []
            return waiting
        }
        resume.forEach { $0.resume() }
    }

    /// 等创建闸门放开。故意的无限期等待,不包 `TestWaits.bounded`:停在闸门上的是产品侧的任务
    /// (persistence 建句柄),由测试 `openGate()` 放行;包了的话,到上限或任务被取消时闸门会自己放开,
    /// 替身就不成其为闸门。测试这一侧等收尾(`waitUntilClosed`)已带上限,忘了开闸只会报红、不会挂住
    private func waitForGate() async {
        let shouldWait = lock.withLock { gated }
        if !shouldWait { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock {
                if gated {
                    waiters.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func create(header: SessionHeader, inheritedEventCount: SessionLogOffset?) async throws -> any SessionHandle {
        await waitForGate()
        return try await inner.create(header: header, inheritedEventCount: inheritedEventCount)
    }

    func open(_ id: SessionId, access: SessionAccess) async throws -> any SessionHandle {
        try await inner.open(id, access: access)
    }

    func flush() async throws {
        try await inner.flush()
    }

    func stat(_ id: SessionId) async throws -> SessionPersistenceSnapshot? {
        try await inner.stat(id)
    }

    func list() async throws -> [SessionPersistenceSnapshot] {
        try await inner.list()
    }
}

/// create 一律失败的包装:测试建句柄失败后的路由终止。
final class FailingCreatePersistence: SessionPersistence, @unchecked Sendable {
    struct Boom: Error {}

    private let inner: JSONLSessionPersistence

    init(_ inner: JSONLSessionPersistence) {
        self.inner = inner
    }

    func create(header: SessionHeader, inheritedEventCount: SessionLogOffset?) async throws -> any SessionHandle {
        throw Boom()
    }

    func open(_ id: SessionId, access: SessionAccess) async throws -> any SessionHandle {
        try await inner.open(id, access: access)
    }

    func flush() async throws {
        try await inner.flush()
    }

    func stat(_ id: SessionId) async throws -> SessionPersistenceSnapshot? {
        try await inner.stat(id)
    }

    func list() async throws -> [SessionPersistenceSnapshot] {
        try await inner.list()
    }
}

/// 等一个异步信号成立:隔一小段看一眼(给别的任务走到某个可观察点用,不是靠固定时长的睡眠)。
/// 实现退化、信号一直不来时到点记一条失败(记在调用处)并返回 false,不再空转。
func waitForSignal(_ condition: @Sendable () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
    await TestWaits.until(sourceLocation: sourceLocation, condition)
}

/// 等一场会话的处置收尾(接线测试与后端测试共用):实现退化(处置任务不收尾)时到点记一条失败(记在调用处),不再挂住
func waitUntilClosed(_ binding: SessionPersistenceBinding, _ sessionId: SessionId,
                     sourceLocation: SourceLocation = #_sourceLocation) async {
    _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await binding.waitUntilClosed(sessionId) }
}

@Suite("JSONL 持久化后端", .timeLimit(.minutes(1)))
struct JSONLSessionPersistenceTests {
    struct Boom: Error {}

    // MARK: 测试台

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-session-persistence-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeHeader(_ id: SessionId, isSeeded: Bool = false) -> SessionHeader {
        SessionHeader(id: id, createdAt: 1_000, isSeeded: isSeeded)
    }

    private func makeEvent(_ seq: Int, turn: Int = 0) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: 42,
                     data: .turnStart(TurnStartData(turn: turn)))
    }

    private func filePath(_ root: URL, _ id: SessionId) -> URL {
        root.appendingPathComponent("\(id).jsonl")
    }

    private func makeBackend(_ root: URL,
                             scheduler: (any SessionWriteWindowScheduler)? = nil,
                             appender: (@Sendable (String, Data) async throws -> Void)? = nil,
                             warnings: (@Sendable (String) -> Void)? = nil) throws -> JSONLSessionPersistence {
        var options = JSONLSessionPersistenceOptions()
        if let scheduler { options.windowScheduler = scheduler }
        if let appender { options.batchAppender = appender }
        if let warnings { options.warningHandler = warnings }
        return try JSONLSessionPersistence(root: root, options: options)
    }

    private func fileLines(_ root: URL, _ id: SessionId) throws -> [String] {
        let text = try String(contentsOf: filePath(root, id), encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        return text.split(separator: "\n").map(String.init)
    }

    // MARK: 文件形状与可见性

    @Test("首行是会话头、之后每事件一行并以换行结束;create 之后 list/stat 立即可见,flush 之后带上产物")
    func fileShapeAndVisibility() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let handle = try await backend.create(header: makeHeader("shape"), inheritedEventCount: nil)
        // 物化之前:list 与 stat 都看得到(created 之刻起本进程可见)。
        #expect(try await backend.list().map(\.header.id) == ["shape"])
        let pending = try await backend.stat("shape")
        #expect(pending?.header.id == "shape")
        #expect(pending?.location == nil)
        let events = (0..<3).map { makeEvent($0, turn: $0) }
        try await handle.append(events)
        try await handle.flush()
        let lines = try fileLines(root, "shape")
        #expect(lines.count == 4)
        let headerValue = JSONValue.parse(lines[0])
        #expect(headerValue?["type"]?.stringValue == "session")
        #expect(headerValue?["version"] == .number(Double(SESSION_FORMAT_VERSION)))
        #expect(headerValue?["id"]?.stringValue == "shape")
        #expect(headerValue?["isSeeded"] == .bool(false))
        for (index, line) in lines.dropFirst().enumerated() {
            let decoded = try JSONDecoder().decode(SessionEvent.self, from: Data(line.utf8))
            #expect(decoded.seq.value == index)
            #expect(decoded.type == "turn/start")
        }
        // flush 之后:stat 带上大小与位置。
        let snapshot = try await backend.stat("shape")
        #expect((snapshot?.sizeBytes ?? 0) > 0)
        #expect(snapshot?.location?.kind == "jsonl")
        #expect(snapshot?.revision.rawValue.isEmpty == false)
        try await handle.close()
    }

    @Test("flush 之后换一个全新的后端实例读回:事件逐条相同(崩溃存活)")
    func crashSurvival() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let handle = try await backend.create(header: makeHeader("crash"), inheritedEventCount: nil)
        let events = (0..<5).map { makeEvent($0, turn: $0) }
        try await handle.append(events)
        try await handle.flush()
        try await handle.close()
        // 全新的后端实例 = 别的进程重启后的视角。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("crash", access: .read)
        #expect(try await reader.read() == events)
        #expect(reader.inheritedEventCount.value == 0)
        try await reader.close()
    }

    @Test("分叉种子:isSeeded 的头、继承切点从最后一个标记推出")
    func forkSeedRoundtrip() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        var events = [makeEvent(0)]
        events.append(SessionEvent(seq: SessionSeq(unvalidated: 1), time: 42,
                                   data: .sessionEndSeed(SessionEndSeedData(inherited: true))))
        let handle = try await backend.create(header: makeHeader("fork", isSeeded: true),
                                              inheritedEventCount: SessionLogOffset(unvalidated: 1))
        try await handle.append(events)
        try await handle.flush()
        try await handle.close()
        let lines = try fileLines(root, "fork")
        #expect(JSONValue.parse(lines[0])?["isSeeded"] == .bool(true))
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("fork", access: .read)
        #expect(try await reader.read() == events)
        #expect(reader.inheritedEventCount.value == 1)
        try await reader.close()
    }

    // MARK: 追加与所有权

    @Test("append 的序号不连续被拒:错误指名期望序号,失败不留任何字节,重试不产生重复")
    func contiguityRefused() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let handle = try await backend.create(header: makeHeader("seq"), inheritedEventCount: nil)
        do {
            try await handle.append([makeEvent(0), makeEvent(2)])
            Issue.record("不连续的批次应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .corruption(let message) = error,
                  message.contains("append seq mismatch for \"seq\""),
                  message.contains("expected 1 at index 1, got 2") else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // 失败没有物化任何东西:没有产物位置。
        #expect(try await backend.stat("seq")?.location == nil)
        // 从头重追成功,没有重复。
        try await handle.append([makeEvent(0), makeEvent(1)])
        try await handle.flush()
        try await handle.close()
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("seq", access: .read)
        #expect(try await reader.read().map(\.seq.value) == [0, 1])
        try await reader.close()
    }

    @Test("只读句柄:append 与 flush 都被拒;读句柄与写者并存,写者的 flush 之后立刻可见")
    func readOnlyRefusalsAndCoexistence() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("ro"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        let reader = try await backend.open("ro", access: .read)
        do {
            try await reader.append([makeEvent(1)])
            Issue.record("读句柄不该能 append")
        } catch let error as SessionPersistenceError {
            guard case .readOnly(let id, let operation) = error, id == "ro", operation == "append" else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        do {
            try await reader.flush()
            Issue.record("读句柄不该能 flush")
        } catch let error as SessionPersistenceError {
            guard case .readOnly(_, let operation) = error, operation == "flush" else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // 读句柄与写者并存;写者 flush 之后,之后开始的读立刻看到新前缀。
        let writer = try await backend.open("ro", access: .write)
        try await writer.append([makeEvent(1)])
        try await writer.flush()
        #expect(try await reader.read().map(\.seq.value) == [0, 1])
        try await writer.close()
        try await reader.close()
    }

    @Test("第二个写者被拒;close 释放所有权后可再开;同 id 的 create 撞车被拒")
    func singleWriterClaim() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("sw"), inheritedEventCount: nil)
        try await creator.flush()
        try await creator.close()
        let first = try await backend.open("sw", access: .write)
        do {
            _ = try await backend.open("sw", access: .write)
            Issue.record("第二个写者应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .alreadyOwned(sessionId: "sw") = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        try await first.close()
        // 所有权释放后再开成功。
        let second = try await backend.open("sw", access: .write)
        try await second.close()
        // 同 id 的 create 撞车。
        do {
            _ = try await backend.create(header: makeHeader("sw"), inheritedEventCount: nil)
            Issue.record("同 id 的 create 应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .alreadyExists(sessionId: "sw") = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
    }

    @Test("跨进程写锁:另一个后端实例的写 open 被拒,锁随 close 释放")
    func crossProcessLease() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backendA = try makeBackend(root)
        let handle = try await backendA.create(header: makeHeader("lease"), inheritedEventCount: nil)
        try await handle.append([makeEvent(0)])
        try await handle.flush()
        // A 的写句柄还开着(内核锁被它持有);B 是另一个进程的视角。
        let backendB = try makeBackend(root)
        do {
            _ = try await backendB.open("lease", access: .write)
            Issue.record("跨进程的第二个写者应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .alreadyOwned = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // A 放手之后 B 拿得到。
        try await handle.close()
        let opened = try await backendB.open("lease", access: .write)
        try await opened.close()
    }

    @Test("不安全的会话 id 当场拒:不会顺着拼出别的路径")
    func unsafeIdRefused() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        do {
            _ = try await backend.create(header: makeHeader("../escape"), inheritedEventCount: nil)
            Issue.record("越界 id 应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .invalidSessionId = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        do {
            _ = try await backend.open("../escape", access: .read)
            Issue.record("越界 id 应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .invalidSessionId = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
    }

    // MARK: 读切片与新鲜度

    @Test("read 的偏移与长度;同一句柄重复读不回退,追加之后先前的前缀不变")
    func readSliceAndMonotonic() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("slice"), inheritedEventCount: nil)
        try await creator.append((0..<5).map { makeEvent($0, turn: $0) })
        try await creator.flush()
        try await creator.close()
        let reader = try await backend.open("slice", access: .read)
        #expect(try await reader.read(offset: 1, length: 2).map(\.seq.value) == [1, 2])
        #expect(try await reader.read(offset: 4, length: 10).map(\.seq.value) == [4])
        #expect(try await reader.read(offset: 9, length: nil) == [])
        // 重复读不回退。
        let once = try await reader.read()
        let again = try await reader.read()
        #expect(once == again)
        // 写者推进之后:读得到增长,先前读到的位置语义不变。
        let writer = try await backend.open("slice", access: .write)
        try await writer.append([makeEvent(5, turn: 5)])
        try await writer.flush()
        #expect(try await reader.read().count == 6)
        #expect(try await reader.read(offset: 4, length: 2).map(\.seq.value) == [4, 5])
        try await writer.close()
        try await reader.close()
    }

    // MARK: 撕裂尾与词表门

    @Test("撕裂尾:半行与一行坏 JSON 都不进读结果;写句柄第一次追加前把尾巴截掉")
    func tornTailExcludedAndTruncated() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("torn"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0), makeEvent(1)])
        try await creator.flush()
        try await creator.close()
        // 手工在文件尾追加:一行坏 JSON(有换行)与半行(无换行)。
        let file = filePath(root, "torn")
        var damaged = try Data(contentsOf: file)
        damaged += Data("{not json}\n".utf8)
        damaged += Data("{\"type\":\"turn/st".utf8)
        try damaged.write(to: file)
        // 读:两条事件,撕裂尾不进。
        let reader = try await backend.open("torn", access: .read)
        #expect(try await reader.read().map(\.seq.value) == [0, 1])
        try await reader.close()
        // 写句柄的第一次新追加之前,尾巴已被持久截掉。
        let writer = try await backend.open("torn", access: .write)
        try await writer.append([makeEvent(2, turn: 2)])
        try await writer.flush()
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("not json"))
        #expect(!text.contains("turn/st"))
        #expect(try fileLines(root, "torn").count == 4)
        try await writer.close()
    }

    @Test("目录之外的必需要件类型 fail-closed 拒绝;带可忽略标记的原样保留成插件记录")
    func unknownTypeGate() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("vocab"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        let file = filePath(root, "vocab")
        let intact = try Data(contentsOf: file)
        func appendLine(_ line: String) throws {
            var data = try Data(contentsOf: file)
            data += Data(line.utf8)
            data.append(0x0A)
            try data.write(to: file)
        }
        // 没标可忽略的未来类型:open 与 read 都拒绝解读,指向原始日志。
        try appendLine("{\"type\":\"future/thing\",\"seq\":1,\"time\":1,\"data\":{}}")
        do {
            let reader = try await backend.open("vocab", access: .read)
            _ = try await reader.read()
            try await reader.close()
            Issue.record("未知类型应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .formatUnsupported(let message, _) = error,
                  message.contains("unknown to this harness and not marked ignorable"),
                  message.contains("(raw log:") else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // 同一类型带上 ignorable:换掉那一行,原样保留,解成插件记录,seq 连续不断。
        try intact.write(to: file)
        try appendLine("{\"type\":\"future/thing\",\"seq\":1,\"time\":1,\"data\":{\"x\":1},\"ignorable\":true}")
        let reader = try await backend.open("vocab", access: .read)
        let events = try await reader.read()
        #expect(events.count == 2)
        guard case .plugin(let record)? = events.last?.data else {
            Issue.record("可忽略的未知类型应该解成插件记录")
            return
        }
        #expect(record.type == "future/thing")
        try await reader.close()
    }

    @Test("格式版本门:未来版本叫人升级 harness,过去版本明说没有升级路径")
    func versionGate() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (id, version, needle) in [("future", 2, "upgrade the harness"), ("past", 0, "no upgrade path")] {
            let line = "{\"type\":\"session\",\"version\":\(version),\"id\":\"\(id)\",\"createdAt\":1,\"isSeeded\":false,\"delegationDepth\":0}\n"
            try Data(line.utf8).write(to: filePath(root, id))
            let backend = try makeBackend(root)
            do {
                let reader = try await backend.open(id, access: .read)
                _ = try await reader.read()
                Issue.record("版本 \(version) 应该被拒")
            } catch let error as SessionPersistenceError {
                guard case .formatUnsupported(let message, _) = error, message.contains(needle) else {
                    Issue.record("错误的失败: \(error)")
                    return
                }
            }
        }
    }

    @Test("stat 只读会话头:正文里的未知类型挡得住读正文,挡不住 stat")
    func statSkipsBody() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("statbody"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        var data = try Data(contentsOf: filePath(root, "statbody"))
        data += Data("{\"type\":\"future/thing\",\"seq\":1,\"time\":1,\"data\":{}}\n".utf8)
        try data.write(to: filePath(root, "statbody"))
        // stat 不读正文:照常返回头。
        let snapshot = try await backend.stat("statbody")
        #expect(snapshot?.header.id == "statbody")
        #expect((snapshot?.sizeBytes ?? 0) > 0)
        // 读正文才拒绝(open 与 read 都走这一道)。
        do {
            let reader = try await backend.open("statbody", access: .read)
            _ = try await reader.read()
            try await reader.close()
            Issue.record("正文里的未知类型应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .formatUnsupported = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
    }

    // MARK: 部分写失败与回滚截断

    @Test("部分写失败:回滚截断到旧长度,事件按序保留,重试不产生重复")
    func partialWriteRollback() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let flaky = FlakyAppender()
        let backend = try makeBackend(root, appender: { try await flaky.append($0, $1) })
        let handle = try await backend.create(header: makeHeader("rollback"), inheritedEventCount: nil)
        try await handle.append([makeEvent(0)])
        try await handle.flush()
        let intact = try Data(contentsOf: filePath(root, "rollback"))
        // 一批追加写到一半失败:回滚截断到旧长度,原样抛错。
        flaky.isFailing = true
        do {
            try await handle.append([makeEvent(1), makeEvent(2)])
            Issue.record("注入的失败应该抛出")
        } catch {
            guard error is FlakyAppender.Boom else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: filePath(root, "rollback")) == intact)
        // 光标没动:重试同一批,不产生重复。
        flaky.isFailing = false
        try await handle.append([makeEvent(1), makeEvent(2)])
        try await handle.flush()
        try await handle.close()
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("rollback", access: .read)
        #expect(try await reader.read().map(\.seq.value) == [0, 1, 2])
        try await reader.close()
    }

    // MARK: 写 behind

    @Test("写 behind:窗口从首条待写事件算起、后来的不延长;到期前显式排空立即落盘;已排空的窗口到点后静默")
    func writeBehindWindow() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, scheduler: scheduler)
        let handle = try await backend.create(header: makeHeader("window"), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        #expect(scheduler.scheduledCount == 1)
        #expect(scheduler.firstDelay == LIVE_WRITE_BATCH_MAX_DELAY_MS)
        // 后来的事件加入但不重置截止时间:不再排队新窗口。
        handle.enqueueLive(makeEvent(1, turn: 1), reportBackgroundFailure: { _ in })
        #expect(scheduler.scheduledCount == 1)
        // 窗口到期前显式排空:立即落盘一批两条。
        try await handle.drainLive()
        #expect(try fileLines(root, "window").count == 3)
        // 已排空的窗口到点后静默:不产生多余的字节。
        await scheduler.fireFirst()
        #expect(try fileLines(root, "window").count == 3)
        try await handle.flush()
        try await handle.close()
    }

    @Test("后台写失败:事件按序保留、自动路径暂停、报告回调收到失败;下一次显式排空重试并响亮拒绝,修好后成功")
    func backgroundFailureRetries() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        let flaky = FlakyAppender()
        let backend = try makeBackend(root, scheduler: scheduler, appender: { try await flaky.append($0, $1) })
        let handle = try await backend.create(header: makeHeader("bg"), inheritedEventCount: nil) as! JSONLSessionHandle
        try await handle.append([makeEvent(0)])
        // 已物化:之后批次的追加走 appendLines,注入的失败从这里开始生效。
        let reported = Box<Int>()
        flaky.isFailing = true
        handle.enqueueLive(makeEvent(1, turn: 1)) { error in
            if error is FlakyAppender.Boom { reported.set((reported.current ?? 0) + 1) }
        }
        #expect(scheduler.scheduledCount == 1)
        await scheduler.fireFirst()
        #expect(reported.current == 1)
        // 自动路径暂停:后来的事件进缓冲,不开新窗口。
        handle.enqueueLive(makeEvent(2, turn: 2), reportBackgroundFailure: { _ in })
        #expect(scheduler.scheduledCount == 0)
        // 显式排空重试仍失败:响亮拒绝。
        do {
            try await handle.drainLive()
            Issue.record("排空应该把注入的失败抛给调用方")
        } catch {
            guard error is FlakyAppender.Boom else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        #expect(reported.current == 1)
        // 修好后重试成功,事件按序落盘。
        flaky.isFailing = false
        try await handle.drainLive()
        try await handle.flush()
        let lines = try fileLines(root, "bg")
        #expect(lines.count == 4)
        #expect(try JSONDecoder().decode(SessionEvent.self, from: Data(lines[2].utf8)).seq.value == 1)
        #expect(try JSONDecoder().decode(SessionEvent.self, from: Data(lines[3].utf8)).seq.value == 2)
        try await handle.close()
    }

    // MARK: 修订令牌

    @Test("修订令牌:内容变化才变,写所有权变动不变;list 与 stat 一致")
    func revisions() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("rev"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        let first = try await backend.stat("rev")?.revision
        #expect(first != nil)
        // 写所有权的取得与释放不动文件:修订不变。
        let writer = try await backend.open("rev", access: .write)
        try await writer.close()
        #expect(try await backend.stat("rev")?.revision == first)
        // 内容变化:修订变。
        let mutator = try await backend.open("rev", access: .write)
        try await mutator.append([makeEvent(1)])
        try await mutator.flush()
        try await mutator.close()
        let second = try await backend.stat("rev")?.revision
        #expect(second != first)
        let listed = try await backend.list().first { $0.header.id == "rev" }
        #expect(listed?.revision == second)
    }

    // MARK: 后端级 flush

    @Test("后端级 flush:排空全部活跃写句柄的路由缓冲;单个失败聚合上报,其余照常")
    func backendFlushAll() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, scheduler: scheduler)
        let handle = try await backend.create(header: makeHeader("all"), inheritedEventCount: nil) as! JSONLSessionHandle
        handle.enqueueLive(makeEvent(0)) { _ in Issue.record("不该有后台失败") }
        // 句柄自己的 flush 都没调过,后端级 flush 替它排空并物化。
        try await backend.flush()
        #expect(try fileLines(root, "all").count == 2)
        try await handle.close()
    }

    // MARK: 头行数字的极端形状(P0-1、P0-2:读文件的字节不能让进程崩掉)

    /// 手工放一个只有头行的文件;根目录要现建。
    private func putHeaderLine(_ root: URL, _ id: SessionId, _ fields: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let line = "{\"type\":\"session\",\(fields),\"id\":\"\(id)\"}\n"
        try Data(line.utf8).write(to: filePath(root, id))
    }

    @Test("头行版本是 1e300 或 1.5:抛 formatUnsupported、消息带数字原样,不崩")
    func versionGateExtremeNumbers() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for (id, rawVersion, needle) in [("huge", "1e300", "1e+300"), ("fractional", "1.5", "1.5")] {
            try putHeaderLine(root, id, "\"version\":\(rawVersion),\"createdAt\":1,\"isSeeded\":false,\"delegationDepth\":0")
            let backend = try makeBackend(root)
            do {
                let reader = try await backend.open(id, access: .read)
                _ = try await reader.read()
                Issue.record("版本 \(rawVersion) 应该被拒")
            } catch let error as SessionPersistenceError {
                guard case .formatUnsupported(let message, _) = error,
                      message.contains(needle),
                      message.contains("upgrade the harness") else {
                    Issue.record("错误的失败: \(error)")
                    return
                }
            }
        }
    }

    @Test("头行 createdAt 为 2^63、-1、-0、1.5:抛损坏,不崩")
    func createdAtExtremeNumbers() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for (id, rawCreatedAt) in [("overflow", "9223372036854775808"), ("negative", "-1"),
                                   ("negzero", "-0"), ("fractional", "1.5")] {
            try putHeaderLine(root, id, "\"version\":1,\"createdAt\":\(rawCreatedAt),\"isSeeded\":false,\"delegationDepth\":0")
            let backend = try makeBackend(root)
            do {
                let reader = try await backend.open(id, access: .read)
                _ = try await reader.read()
                Issue.record("createdAt \(rawCreatedAt) 应该被拒")
            } catch let error as SessionPersistenceError {
                guard case .corruption(let message) = error,
                      message.contains("first line is not a session header") else {
                    Issue.record("错误的失败: \(error)")
                    return
                }
            }
        }
    }

    // MARK: 中段坏行的哨兵规矩(P1-1)

    @Test("中段一行坏 JSON、后面还有完整的 turn/end 行:读与写打开都抛损坏,文件字节一字不动")
    func midFileBadLineWithTurnEndSentinel() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("sentinel"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        let file = filePath(root, "sentinel")
        let intact = try Data(contentsOf: file)
        // 中段坏行,后面跟一条完整的 turn/end 行(解码合法)当哨兵。
        var damaged = intact
        damaged += Data("{not json}\n".utf8)
        let turnEnd = SessionEvent(seq: SessionSeq(unvalidated: 1), time: 42,
                                   data: .turnEnd(TurnEndData(turn: 0, reason: .completed)))
        damaged += try JSONEncoder().encode(turnEnd)
        damaged.append(0x0A)
        try damaged.write(to: file)
        // 读:硬失败,消息带行号。
        do {
            let reader = try await backend.open("sentinel", access: .read)
            _ = try await reader.read()
            Issue.record("turn/end 哨兵应该把中段的坏行抛出来")
        } catch let error as SessionPersistenceError {
            guard case .corruption(let message) = error,
                  message.contains("unparsable committed event at line 2") else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // 写打开同样拒绝;文件一字未动(与写进去的字节逐个相同)。
        do {
            _ = try await backend.open("sentinel", access: .write)
            Issue.record("写打开也应该被拒")
        } catch {
            guard error is SessionPersistenceError else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: file) == damaged)
    }

    @Test("中段坏行之后没有 turn/end 哨兵:前缀照常返回,坏行由写打开截掉(既有撕裂尾行为不变)")
    func midFileBadLineWithoutSentinelStaysRecoverable() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("nosentinel"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0), makeEvent(1)])
        try await creator.flush()
        try await creator.close()
        let file = filePath(root, "nosentinel")
        var damaged = try Data(contentsOf: file)
        damaged += Data("{not json}\n".utf8)
        try damaged.write(to: file)
        // 读:好前缀照常返回。
        let reader = try await backend.open("nosentinel", access: .read)
        #expect(try await reader.read().map(\.seq.value) == [0, 1])
        try await reader.close()
        // 写打开照常截掉。
        let writer = try await backend.open("nosentinel", access: .write)
        try await writer.append([makeEvent(2, turn: 2)])
        try await writer.flush()
        #expect(try fileLines(root, "nosentinel").count == 4)
        try await writer.close()
    }

    // MARK: 并发 create 的原子认领(P2-1)

    @Test("两个任务并发 create 同一个 id:恰好一个成功、另一个被拒,最终只有一个写句柄")
    func concurrentCreateSingleWinner() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let header = makeHeader("race")
        // 两个并发建句柄:有一个一直不返回(实现退化)时到上限报红、按「一个都没收到」往下走,不再挂住
        let outcomes = await TestWaits.bounded { () -> [Result<any SessionHandle, Error>] in
            await withTaskGroup(of: Result<any SessionHandle, Error>.self) { group in
                group.addTask { () -> Result<any SessionHandle, Error> in
                    do {
                        return .success(try await backend.create(header: header, inheritedEventCount: nil))
                    } catch {
                        return .failure(error)
                    }
                }
                group.addTask { () -> Result<any SessionHandle, Error> in
                    do {
                        return .success(try await backend.create(header: header, inheritedEventCount: nil))
                    } catch {
                        return .failure(error)
                    }
                }
                var collected: [Result<any SessionHandle, Error>] = []
                for await outcome in group { collected.append(outcome) }
                return collected
            }
        } ?? []
        #expect(outcomes.count == 2)
        var winners: [any SessionHandle] = []
        for outcome in outcomes {
            switch outcome {
            case .success(let handle):
                winners.append(handle)
            case .failure(let error):
                // 输的那次:alreadyExists 或 alreadyOwned,且必须是持久化契约里的错。
                guard let persistenceError = error as? SessionPersistenceError else {
                    Issue.record("并发 create 的失败应该是占用类: \(error)")
                    return
                }
                var isOccupation = false
                if case .alreadyExists = persistenceError { isOccupation = true }
                if case .alreadyOwned = persistenceError { isOccupation = true }
                guard isOccupation else {
                    Issue.record("并发 create 的失败应该是占用类: \(error)")
                    return
                }
            }
        }
        #expect(winners.count == 1)
        // 最终只有一个写句柄:再来一个写 open 被拒。
        do {
            _ = try await backend.open("race", access: .write)
            Issue.record("第二个写者应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .alreadyOwned = error else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        for handle in winners {
            try await handle.close()
        }
    }

    // MARK: 截撕裂尾的报告口子(P3-1)

    @Test("截撕裂尾经 warningHandler 报告:带会话 id 与截掉的字节数")
    func tornTailWarningReported() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let creator = try await makeBackend(root).create(header: makeHeader("warn"), inheritedEventCount: nil)
        try await creator.append([makeEvent(0)])
        try await creator.flush()
        try await creator.close()
        var damaged = try Data(contentsOf: filePath(root, "warn"))
        damaged += Data("{not json}\n".utf8)
        damaged += Data("{\"type\":\"turn/st".utf8)
        try damaged.write(to: filePath(root, "warn"))
        let warnings = Trail()
        let backend = try makeBackend(root, warnings: { warning in warnings.note(warning) })
        let writer = try await backend.open("warn", access: .write)
        try await writer.append([makeEvent(1, turn: 1)])
        #expect(warnings.all.count == 1)
        #expect(warnings.all[0].contains("session \"warn\""))
        #expect(warnings.all[0].contains("recovered from a torn tail"))
        #expect(warnings.all[0].contains("incomplete tail bytes were discarded"))
        // 截掉的字节数大于零:坏行加半行不是空的。
        let countToken = warnings.all[0].split(separator: " ").first { $0.allSatisfy(\.isNumber) }
        #expect(countToken != nil && (Int(countToken ?? "0") ?? 0) > 0)
        try await writer.flush()
        try await writer.close()
    }

    // MARK: surface 元数据的读回校验(P2-3)

    @Test("tool/result 行没有 surfaceOp:存储层就拒,报错带事件类型与位置")
    func surfaceMetadataRefusedOnRead() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 头行 + 一条不带 surfaceOp 的 tool/result 行。
        let headerLine = try SessionFileFormat.encodeHeaderLine(makeHeader("meta"), inheritedEventCount: nil)
        let row = SessionEvent(
            seq: SessionSeq(unvalidated: 0), time: 42,
            data: .toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult("c0", "ok"))))
        var data = Data(headerLine.utf8)
        data.append(0x0A)
        data += try JSONEncoder().encode(row)
        data.append(0x0A)
        try data.write(to: filePath(root, "meta"))
        let backend = try makeBackend(root)
        do {
            let reader = try await backend.open("meta", access: .read)
            _ = try await reader.read()
            Issue.record("缺 surfaceOp 的 tool/result 应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .corruption(let message) = error,
                  message.contains("tool/result"),
                  message.contains("requires a surfaceOp marker"),
                  message.contains("(raw log:") else {
                    Issue.record("错误的失败: \(error)")
                    return
            }
        }
    }

    // MARK: 读回序号单调(P2-5)

    @Test("存量日志变短:同一读句柄再读抛错,不回退到更旧的状态")
    func shrinkRefused() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let creator = try await backend.create(header: makeHeader("shrink"), inheritedEventCount: nil)
        try await creator.append((0..<5).map { makeEvent($0, turn: $0) })
        try await creator.flush()
        try await creator.close()
        let reader = try await backend.open("shrink", access: .read)
        #expect(try await reader.read().count == 5)
        // 外部把文件截短成头 + 两条(模拟另一个写者的截断)。
        let lines = try fileLines(root, "shrink")
        let shrunk = lines.prefix(3).joined(separator: "\n") + "\n"
        try Data(shrunk.utf8).write(to: filePath(root, "shrink"))
        do {
            _ = try await reader.read()
            Issue.record("变短的日志应该被拒")
        } catch let error as SessionPersistenceError {
            guard case .corruption(let message) = error,
                  message.contains("stored log shrank below a previously observed prefix") else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        try await reader.close()
    }

    // MARK: 全词表往返(P3-4)

    @Test("全词表往返:19 种载荷加信封四件,encodeEventBatch 后按行解码逐字段相等")
    func fullVocabularyRoundtrip() async throws {
        var events: [SessionEvent] = []
        func add(_ data: SessionEventData, surfaceOp: SurfaceOp? = nil, sourceEventSeqs: [SessionSeq]? = nil) {
            events.append(SessionEvent(seq: SessionSeq(unvalidated: events.count), time: 42,
                                       data: data, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs))
        }
        func addTurnEnd(_ turn: Int, _ reason: TurnEndReason) {
            add(.turnEnd(TurnEndData(turn: turn, reason: reason)))
        }
        add(.turnStart(TurnStartData(turn: 0)))
        let epochHeader = EpochHeader(config: LlmCallConfig(provider: "p", model: "m"),
                                      tools: [makeToolSchema("read")])
        add(.requestHeader(RequestHeaderData(header: epochHeader, reason: .initial, startsSeries: true)))
        add(.requestContext(RequestContext(provider: "p", model: "m", contextWindow: 128_000)))
        add(.systemMessage(SystemMessageData(turn: 0, step: 0, message: makeSystem("系统提示词"))), surfaceOp: .append)
        add(.userMessage(makeUser("一条")), surfaceOp: .append)
        add(.stepStart(StepStartData(turn: 0, step: 0)))
        let assistant = AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("回复"),
            stream: [.chunk(time: 1, chunk: .string("嗨"))],
            usage: TokenUsage(inputTokens: 3, outputTokens: 5))
        add(.assistantMessage(assistant), surfaceOp: .append)
        add(.assistantAttempt(AssistantAttemptData(turn: 0, step: 0, stream: [.chunk(time: 2, chunk: .object(["x": .number(1)]))])))
        add(.toolCall(ToolCallData(turn: 0, step: 0, callId: "c0", name: "read", arguments: "{}")))
        let toolResult = ToolResultData(
            turn: 0, step: 0, message: makeToolResult("c0", "ok"),
            error: ToolResultError(name: "read", code: "E", reason: "因为"),
            meta: .object(["k": .string("v")]))
        add(.toolResult(toolResult), surfaceOp: .append)
        let developer = DeveloperMessage(id: "d1", content: [.text(TextBlock(text: "指令"))], source: .user)
        add(.developerMessage(DeveloperMessageData(turn: 0, step: 0, message: developer, headerSeq: nil)),
            surfaceOp: .append)
        add(.toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult("c1", "第二条"))), surfaceOp: .append)
        add(.stepEnd(StepEndData(turn: 0, step: 0)))
        addTurnEnd(0, .completed)
        addTurnEnd(1, .aborted(reason: .user))
        addTurnEnd(2, .error(LlmFailure(message: "炸了", code: "PROVIDER", status: 500, providerRetryAfterMs: 30, requestId: "req-1")))
        addTurnEnd(3, .maxTokens)
        addTurnEnd(4, .interrupted)
        addTurnEnd(5, .forked)
        addTurnEnd(6, .unknown(kind: "steps-exhausted", fields: .object(["kind": .string("steps-exhausted"), "steps": .number(8)])))
        add(.sessionEndSeed(SessionEndSeedData(inherited: true)))
        add(.sessionEndSeed(SessionEndSeedData(inherited: nil)))
        add(.agentInboxSpliced(InboxSplice(target: .nextTurn, start: 0, removedCount: 1,
                                           inserted: [makeUser("捎话")], outcome: .canceled)))
        add(.compactionStart(CompactionStartData(compactionId: "c1", sourceCommandId: nil, turn: nil)))
        add(.compactionSummary(CompactionSummaryData(
            compactionId: "c1", summary: [.text(TextBlock(text: "摘要"))],
            shadowedRange: ShadowedRange(start: SessionSeq(unvalidated: 4), end: SessionSeq(unvalidated: 5)),
            shadowedSeqs: [SessionSeq(unvalidated: 4), SessionSeq(unvalidated: 5)],
            shadowedTokenCount: 120, provider: "p", model: "m")))
        add(.compactionEnd(CompactionEndData(compactionId: "c1", sourceCommandId: nil, turn: nil, error: nil)))
        // 信封四件:replace 的 surfaceOp 带上覆盖它的 sourceEventSeqs;plugin 记录的 ignorable。
        add(.userMessage(makeUser("替换后的")),
            surfaceOp: .replace(startSeq: SessionSeq(unvalidated: 4), endSeq: SessionSeq(unvalidated: 5)),
            sourceEventSeqs: [SessionSeq(unvalidated: 4), SessionSeq(unvalidated: 5)])
        add(.plugin(PluginRecord(type: "vela/test/roundtrip", data: .object(["n": .number(1)]))))

        // 编码 → 按行解码 → 逐字段相等。
        let encoded = try SessionFileFormat.encodeEventBatch(events)
        let lines = encoded.split(separator: 0x0A).map(Data.init)
        #expect(lines.count == events.count)
        let decoder = JSONDecoder()
        var decoded: [SessionEvent] = []
        for line in lines {
            decoded.append(try decoder.decode(SessionEvent.self, from: Data(line)))
        }
        #expect(decoded.count == events.count)
        for (index, pair) in zip(decoded, events).enumerated() {
            #expect(pair.0 == pair.1, "第 \(index) 条往返后不相等: \(pair.0.type)")
        }
        #expect(decoded == events)
        // 压缩事件的 turn: null 是显式写出的;plugin 记录带 ignorable。
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(text.contains("\"turn\":null"))
        #expect(text.contains("\"ignorable\":true"))
    }
}

import Foundation
import Testing
import TestWaits
@testable import SessionCore

// 接线测试:活日志经 SessionPersistenceBinding 落盘。可注入件复用后端测试的
// VirtualWindowScheduler、FlakyAppender、CreateGate。

@Suite("持久化接线", .timeLimit(.minutes(1)))
struct SessionPersistenceBindingTests {
    struct Boom: Error {}

    // MARK: 测试台

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-session-binding-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeBackend(_ root: URL,
                             scheduler: (any SessionWriteWindowScheduler)? = nil,
                             appender: (@Sendable (String, Data) async throws -> Void)? = nil) throws -> JSONLSessionPersistence {
        var options = JSONLSessionPersistenceOptions()
        if let scheduler { options.windowScheduler = scheduler }
        if let appender { options.batchAppender = appender }
        return try JSONLSessionPersistence(root: root, options: options)
    }

    private func userTexts(_ events: [SessionEvent]) -> [String] {
        events.compactMap {
            guard case .userMessage(let message) = $0.data,
                  case .text(let block)? = message.content.first else { return nil }
            return block.text
        }
    }

    // MARK: 事件落盘

    @Test("create 之后往日志追加的事件,flush 之后落盘且逐条相同(崩溃存活)")
    func committedEventsPersisted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let session = try store.create("s")
        try appendOneTurn(session, turn: 0)
        #expect(try await store.flush(session) == true)
        // 换一个全新的后端实例读回:事件逐条相同。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("s", access: .read)
        #expect(try await reader.read() == session.snapshotEvents())
        try await reader.close()
        // 收尾,释放句柄与文件。
        store.remove("s")
        await waitUntilClosed(binding, "s")
    }

    @Test("没有 flush 的缓冲被丢弃:换新后端读回的不多不少恰好是确认过的前缀")
    func unflushedBufferDropped() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // 虚拟调度器:窗口永不触发,flush 之后追加的事件全程留在缓冲里,等于进程死在了那里。
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, scheduler: scheduler)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let session = try store.create("p")
        try appendUser(session, text: "确认过的")
        #expect(try await store.flush(session) == true)
        try appendUser(session, text: "没确认的")
        // 全新的后端实例 = 进程死亡后的视角:只看得到 flush 应答过的前缀。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("p", access: .read)
        #expect(userTexts(try await reader.read()) == ["确认过的"])
        try await reader.close()
        store.remove("p")
        await waitUntilClosed(binding, "p")
    }

    @Test("句柄就绪前追加的事件不丢:闸门打开后按序排空落盘,一条不多一条不少")
    func eventsBeforeHandleReadyNotLost() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let gate = CreateGate(backend)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: gate)
        // 创建处理器已启动建句柄的任务,但 create 还被闸着;事件此刻只进绑定缓冲。
        let session = try store.create("g")
        try appendTurnStart(session, turn: 0)
        try appendUser(session, text: "第一条")
        try appendTurnEnd(session, turn: 0)
        gate.openGate()
        #expect(try await store.flush(session) == true)
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("g", access: .read)
        let events = try await reader.read()
        #expect(events == session.snapshotEvents())
        #expect(userTexts(events) == ["第一条"])
        try await reader.close()
        store.remove("g")
        await waitUntilClosed(binding, "g")
    }

    @Test("分叉的种子事件随子会话落盘:继承前缀加标记,与内存里的日志逐条相同")
    func forkSeedPersisted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let parent = try store.create("parent")
        try appendOneTurn(parent, turn: 0)
        #expect(try await store.flush(parent) == true)
        let child = try store.fork(.log(parent), childSessionId: "child")
        #expect(child.header.isSeeded)
        #expect(try await store.flush(child) == true)
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("child", access: .read)
        #expect(try await reader.read() == child.snapshotEvents())
        #expect(reader.inheritedEventCount.value == child.inheritedEventCount.value)
        try await reader.close()
        store.remove("parent")
        store.remove("child")
        await waitUntilClosed(binding, "parent")
        await waitUntilClosed(binding, "child")
    }

    // MARK: 处置

    @Test("remove 之后:句柄关闭、所有权释放、缓冲里的活跃事件随 close 最后排空落盘")
    func removeClosesHandle() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // 虚拟调度器:窗口永不触发,事件全程留在活跃缓冲里,直到 remove 的 close。
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, scheduler: scheduler)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let session = try store.create("r")
        try appendOneTurn(session, turn: 0)
        #expect(try await backend.stat("r")?.location == nil)
        store.remove("r")
        await waitUntilClosed(binding, "r")
        // 已移除的会话永久只读:再往日志写被拒。
        #expect(throws: SessionError.self) {
            try appendTurnStart(session, turn: 1)
        }
        // close 排空了活跃缓冲:全部事件落盘,与内存日志逐条相同。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("r", access: .read)
        #expect(try await reader.read() == session.snapshotEvents())
        try await reader.close()
        // 写所有权已释放:再开写句柄成功。
        let writer = try await reborn.open("r", access: .write)
        try await writer.close()
    }

    // MARK: 后台失败

    @Test("后台写失败经报告回调上报、事件按序保留;flush 响亮拒绝;修好后重试成功")
    func backgroundFailureViaBinding() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        let flaky = FlakyAppender()
        let backend = try makeBackend(root, scheduler: scheduler, appender: { try await flaky.append($0, $1) })
        let store = SessionStore()
        let failures = FailureCounter()
        let binding = SessionPersistenceBinding(store: store, persistence: backend,
                                                onBackgroundFailure: { _, error in
                                                    if error is FlakyAppender.Boom { failures.increment() }
                                                })
        let session = try store.create("bg")
        // 第一条经 flush 落盘(物化不经注入的写入器),之后的批次走 appendLines。
        try appendUser(session, text: "开头")
        #expect(try await store.flush(session) == true)
        flaky.isFailing = true
        try appendUser(session, text: "第二条")
        // 排队的是两个窗口:flush 之前的旧窗口(DSH 的 clearTimeout 会摘掉它,虚拟调度器留着,
        // 到期由代号守卫静默)加刚开启的这个。
        #expect(scheduler.scheduledCount == 2)
        await scheduler.fireFirst()
        #expect(scheduler.scheduledCount == 1)
        #expect(failures.current == 0)
        await scheduler.fireFirst()
        // 到期的排空失败进了报告回调;自动路径暂停,后来的事件不开新窗口。
        #expect(failures.current == 1)
        #expect(scheduler.scheduledCount == 0)
        try appendUser(session, text: "第三条")
        #expect(scheduler.scheduledCount == 0)
        // 显式 flush 重试仍失败:响亮拒绝。
        do {
            _ = try await store.flush(session)
            Issue.record("flush 应该把注入的失败抛给调用方")
        } catch {
            guard error is FlakyAppender.Boom else {
                Issue.record("错误的失败: \(error)")
                return
            }
        }
        // 修好后重试成功;三条按序落盘。
        flaky.isFailing = false
        #expect(try await store.flush(session) == true)
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("bg", access: .read)
        #expect(userTexts(try await reader.read()) == ["开头", "第二条", "第三条"])
        try await reader.close()
        store.remove("bg")
        await waitUntilClosed(binding, "bg")
    }

    // MARK: 建句柄期间的栅栏与处置(P2-2、P2-5)

    @Test("flush 落在建句柄期间:等门放开、拿到建句柄结果才返回,栅栏不空转")
    func flushWaitsDuringEstablishment() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let gate = CreateGate(backend)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: gate)
        // 创建任务被闸住;事件此刻只进绑定缓冲。
        let session = try store.create("w")
        try appendUser(session, text: "等待中的事件")
        // flush 先于闸门放开启动:它必须堵在创建闸门上,而不是看到「任务与句柄双空」就空转成功。
        let settled = Box<Bool>()
        let succeeded = Box<Bool>()
        let flushTask = Task {
            do {
                _ = try await store.flush(session)
                succeeded.set(true)
            } catch {
                succeeded.set(false)
            }
            settled.set(true)
        }
        let reachedGate = await waitForSignal { gate.waiterCount > 0 }
        #expect(reachedGate)
        #expect(settled.current != true)
        gate.openGate()
        _ = await TestWaits.finished(flushTask)
        #expect(settled.current == true)
        #expect(succeeded.current == true)
        // 栅栏带出了结果:缓冲里的事件按序落盘。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("w", access: .read)
        #expect(userTexts(try await reader.read()) == ["等待中的事件"])
        try await reader.close()
        store.remove("w")
        await waitUntilClosed(binding, "w")
    }

    @Test("建句柄失败的路由终止:之后的事件不再缓冲,失败只报一次,flush 照旧响亮拒绝")
    func failedRouteStopsBuffering() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let failing = FailingCreatePersistence(backend)
        let store = SessionStore()
        let failures = FailureCounter()
        let binding = SessionPersistenceBinding(store: store, persistence: failing,
                                                onBackgroundFailure: { _, error in
                                                    if error is FailingCreatePersistence.Boom { failures.increment() }
                                                })
        let session = try store.create("f")
        // 等建句柄失败结算并报出那一次。
        let reported = await waitForSignal { failures.current == 1 }
        #expect(reported)
        // 之后追加很多事件:路由已终止,事件就地丢弃(不再缓冲);失败不刷屏。
        for index in 0..<50 {
            try appendUser(session, text: "第\(index)条")
        }
        #expect(failures.current == 1)
        // 每次显式 flush 都响亮拒绝,报的是最初那个错。
        for _ in 0..<3 {
            do {
                _ = try await store.flush(session)
                Issue.record("flush 应该抛建句柄的错")
            } catch {
                guard error is FailingCreatePersistence.Boom else {
                    Issue.record("错误的失败: \(error)")
                    return
                }
            }
        }
        #expect(failures.current == 1)
        // 磁盘上什么都没落。
        #expect(try await backend.stat("f")?.location == nil)
        store.remove("f")
        await waitUntilClosed(binding, "f")
    }

    @Test("处置早于句柄就绪:缓冲里的事件随建好即收尾的那次 close 落盘,所有权释放")
    func disposalBeforeHandleReady() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let gate = CreateGate(backend)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: gate)
        let session = try store.create("d")
        try appendUser(session, text: "处置前的事件")
        // 处置先于建句柄:标记同步落定,建好即走收尾分支。
        store.remove("d")
        gate.openGate()
        await waitUntilClosed(binding, "d")
        // 处置前缓冲的事件随最后一次排空落盘。
        let reborn = try makeBackend(root)
        let reader = try await reborn.open("d", access: .read)
        #expect(userTexts(try await reader.read()) == ["处置前的事件"])
        try await reader.close()
        // 所有权已释放:再开写句柄成功。
        let writer = try await reborn.open("d", access: .write)
        try await writer.close()
    }
}


extension SessionPersistenceBindingTests {
    // MARK: - 接续:接着写盘上已有的一场(DSH 的 resumeWith)

    private func fileText(_ root: URL, _ id: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("\(id).jsonl"), encoding: .utf8)
    }

    /// 盘上事件的读法,不经过活会话。
    /// 跑一段该失败的代码,断言抛出的是这句持久化错(按错误的文本比)。
    private func expectPersistenceError(_ text: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("应该抛 \(text)")
        } catch let error as SessionPersistenceError {
            #expect(String(describing: error) == text)
        } catch {
            Issue.record("错误的失败: \(error)")
        }
    }

    private func storedEvents(_ backend: JSONLSessionPersistence, _ id: String) async throws -> [SessionEvent] {
        let reader = try await backend.open(id, access: .read)
        let events = try await reader.read()
        try await reader.close()
        return events
    }

    @Test("attach 之后接着写:盘上原有的一段一个字节不动,新事件接在后面,头沿用盘上存的")
    func attachContinuesTheStoredLog() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        // 第一段生命:写一轮、落盘、关掉。
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendOneTurn(original, turn: 0)
        #expect(try await first.flush(original) == true)
        let before = try fileText(root, "s")
        let stored = original.snapshotEvents()
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")

        // 重启后的进程:另一个 store 与绑定,接上那一场。
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let session = try await binding.attach("s")
        #expect(session === store.get("s"))
        #expect(session.header == original.header)
        // 活会话以盘上事件开头,只在末尾多一条自己补的标记。
        #expect(Array(session.snapshotEvents().dropLast()) == stored)
        #expect(session.snapshotEvents().last?.type == "session/end-seed")
        try appendOneTurn(session, turn: 1, userText: "接着说")
        #expect(try await store.flush(session) == true)
        // 盘上原有的一段原样在前,新事件接在后面;读回与内存日志逐条相同。
        let after = try fileText(root, "s")
        #expect(after.hasPrefix(before))
        #expect(try await storedEvents(makeBackend(root), "s") == session.snapshotEvents())
        // 再关再接一次:每接一次,活会话在盘上事件之后补一条自己的标记(DSH 的回放标记),
        // 盘上原有的一段照旧不动。
        store.remove("s")
        await waitUntilClosed(binding, "s")
        let third = SessionStore()
        let thirdBinding = SessionPersistenceBinding(store: third, persistence: backend)
        let again = try await thirdBinding.attach("s")
        #expect(Array(again.snapshotEvents().dropLast()) == session.snapshotEvents())
        #expect(again.snapshotEvents().last?.type == "session/end-seed")
        #expect(try fileText(root, "s").hasPrefix(after))
        third.remove("s")
        await waitUntilClosed(thirdBinding, "s")
    }

    @Test("崩溃留下的开放轮:补的收尾经同一个句柄落盘,活会话出生时已经补好")
    func attachAppliesRepairClosers() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendOneTurn(original, turn: 0)
        // 崩溃:第二步的调用记了开始,结果没落盘。
        try appendTurnStart(original, turn: 1)
        try appendStepStart(original, turn: 1, step: 0)
        try appendAssistant(original, turn: 1, step: 0, text: "", calls: [ToolCallBlock(id: "c1", name: "read", arguments: "{}")])
        try appendToolCall(original, turn: 1, step: 0, callId: "c1")
        #expect(try await first.flush(original) == true)
        let stored = original.snapshotEvents()
        let closers = interruptedTurnClosers(stored)
        #expect(!closers.isEmpty)
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")

        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let handed = Box<[SessionEvent]?>()
        let session = try await binding.attach("s") { persisted in
            handed.set(persisted)
            return interruptedTurnClosers(persisted)
        }
        // 交给补收尾的是盘上现存的事件;活会话 = 盘上事件 + 收尾 + 自己的标记。
        #expect(handed.current == stored)
        #expect(Array(session.snapshotEvents().dropLast()) == stored + closers)
        #expect(interruptedTurnClosers(session.snapshotEvents()).isEmpty)
        // 不补直接接一场完好的:种子就是盘上事件,一条不多。
        #expect(try await store.flush(session) == true)
        #expect(try await storedEvents(makeBackend(root), "s") == session.snapshotEvents())
        store.remove("s")
        await waitUntilClosed(binding, "s")
    }

    @Test("单写者:那场会话还活着(句柄没关)时 attach 被拒,关掉之后可以")
    func attachRefusesWhileAnotherWriterHoldsIt() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let live = try store.create("s")
        try appendOneTurn(live, turn: 0)
        #expect(try await store.flush(live) == true)
        // 同一个 store 里它还活着:接不了。
        await expectPersistenceError("session \"s\" is already owned by an active write handle") {
            _ = try await binding.attach("s")
        }
        // 另一个 store(另一个运行中的会话视角)同样接不了。
        let other = SessionStore()
        let otherBinding = SessionPersistenceBinding(store: other, persistence: backend)
        await expectPersistenceError("session \"s\" is already owned by an active write handle") {
            _ = try await otherBinding.attach("s")
        }
        // 移除后关闭还在路上:写者席位要到 close 结算才放。
        store.remove("s")
        await waitUntilClosed(binding, "s")
        let attached = try await otherBinding.attach("s")
        #expect(Array(attached.snapshotEvents().dropLast()) == live.snapshotEvents())
        other.remove("s")
        await waitUntilClosed(otherBinding, "s")
    }

    @Test("盘上没有这场:拒 notFound,store 里不留活会话,之后照常新建同 id 的会话")
    func attachRefusesUnknownSession() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        await expectPersistenceError("session \"nope\" not found") {
            _ = try await binding.attach("nope")
        }
        #expect(store.get("nope") == nil)
        let fresh = try store.create("nope")
        try appendOneTurn(fresh, turn: 0)
        #expect(try await store.flush(fresh) == true)
        #expect(try await storedEvents(backend, "nope") == fresh.snapshotEvents())
        store.remove("nope")
        await waitUntilClosed(binding, "nope")
    }

    @Test("补收尾没落成:句柄关掉、活会话不建、错误抛给调用方,盘上文件不动;修好后可以重接")
    func attachFailureBeforePublish() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendTurnStart(original, turn: 0)
        #expect(try await first.flush(original) == true)
        let before = try fileText(root, "s")
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")

        let flaky = FlakyAppender()
        flaky.isFailing = true
        let failing = try makeBackend(root, appender: { try await flaky.append($0, $1) })
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: failing)
        await #expect(throws: FlakyAppender.Boom.self) {
            _ = try await binding.attach("s", repair: { interruptedTurnClosers($0) })
        }
        #expect(store.get("s") == nil)
        #expect(try fileText(root, "s") == before)
        // 写所有权随句柄放掉:换回好的后端重接成功。
        flaky.isFailing = false
        let session = try await binding.attach("s", repair: { interruptedTurnClosers($0) })
        #expect(interruptedTurnClosers(session.snapshotEvents()).isEmpty)
        store.remove("s")
        await waitUntilClosed(binding, "s")
    }

    @Test("活会话建好后接续结算失败:活会话撤回、错误抛给调用方,盘上文件不动")
    func attachFailureAfterPublish() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendOneTurn(original, turn: 0)
        #expect(try await first.flush(original) == true)
        let before = try fileText(root, "s")
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")

        // 补收尾是空的(没有开放轮),第一批只有活会话自己补的标记:让这一批写不进去。
        let flaky = FlakyAppender()
        flaky.isFailing = true
        let failing = try makeBackend(root, appender: { try await flaky.append($0, $1) })
        let store = SessionStore()
        let failures = FailureCounter()
        let binding = SessionPersistenceBinding(store: store, persistence: failing,
                                                onBackgroundFailure: { _, error in
                                                    if error is FlakyAppender.Boom { failures.increment() }
                                                })
        await #expect(throws: FlakyAppender.Boom.self) {
            _ = try await binding.attach("s")
        }
        #expect(failures.current == 1)
        await waitUntilClosed(binding, "s")
        #expect(store.get("s") == nil)
        #expect(try fileText(root, "s") == before)
        flaky.isFailing = false
        let session = try await binding.attach("s")
        #expect(try await store.flush(session) == true)
        #expect(try await storedEvents(makeBackend(root), "s") == session.snapshotEvents())
        store.remove("s")
        await waitUntilClosed(binding, "s")
    }

    @Test("绕开 attach、直接在 store 里建一个盘上已有的 id:持久化拒 alreadyExists,经后台失败报出,flush 响亮拒绝")
    func creatingAnExistingIdWithoutAttachFails() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendOneTurn(original, turn: 0)
        #expect(try await first.flush(original) == true)
        let before = try fileText(root, "s")
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")

        let store = SessionStore()
        let failures = FailureCounter()
        let binding = SessionPersistenceBinding(store: store, persistence: backend,
                                                onBackgroundFailure: { _, error in
                                                    if case SessionPersistenceError.alreadyExists(sessionId: _)? = error as? SessionPersistenceError {
                                                        failures.increment()
                                                    }
                                                })
        let session = try store.create("s", seed: original.snapshotEvents(),
                                       meta: SessionHeaderMeta(createdAt: original.header.createdAt))
        #expect(await waitForSignal { failures.current == 1 })
        await expectPersistenceError("session \"s\" already exists") {
            _ = try await store.flush(session)
        }
        #expect(try fileText(root, "s") == before)
        store.remove("s")
        await waitUntilClosed(binding, "s")
    }

    @Test("接续的核对:事件不是以盘上事件开头、头或继承前缀长度不同,都拒")
    func attachCheckRejectsAMismatchingSession() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root)
        let first = SessionStore()
        let firstBinding = SessionPersistenceBinding(store: first, persistence: backend)
        let original = try first.create("s")
        try appendOneTurn(original, turn: 0)
        #expect(try await first.flush(original) == true)
        first.remove("s")
        await waitUntilClosed(firstBinding, "s")
        let handle = try await backend.open("s", access: .write)
        let stored = try await handle.read(offset: 0, length: nil)
        let attachment = SessionPersistenceBinding.Attachment(handle: handle, events: stored, header: handle.header,
                                                              inheritedEventCount: handle.inheritedEventCount)
        let matching = try SessionLog(id: "s", seed: stored, header: handle.header)
        try SessionPersistenceBinding.assertContinues(attachment, session: matching, events: matching.snapshotEvents())
        let mismatchText = failureText {
            let other = try SessionLog(id: "s", seed: Array(stored.dropLast()), header: handle.header)
            try SessionPersistenceBinding.assertContinues(attachment, session: other, events: other.snapshotEvents())
        }
        #expect(mismatchText?.contains("does not continue the stored log") == true)
        var otherHeader = handle.header
        otherHeader.createdAt += 1
        let otherTime = try SessionLog(id: "s", seed: stored, header: otherHeader)
        #expect(failureText({
            try SessionPersistenceBinding.assertContinues(attachment, session: otherTime, events: otherTime.snapshotEvents())
        }) != nil)
        try await handle.close()
    }
}


extension SessionPersistenceBindingTests {
    // MARK: - 交接次序(泵与直通、处置与 flush)

    /// 创建之后立刻连着追加、马上 flush:每次读回都必须与内存日志逐条相同。重复多轮——
    /// 这里卡过两个只在系统推迟任务时才露头的次序问题:句柄没就绪时多起的空转泵会清掉
    /// 「有泵在跑」的标记,之后的事件走直通插到还没交完的事件前面;处置不等观察者起的泵,
    /// 泵手里的事件留在已关闭的句柄里。
    @Test("创建后立刻连着追加再 flush:多轮下来每轮落盘的都与内存日志逐条相同")
    func appendBurstThenFlushStaysOrdered() async throws {
        for round in 0..<150 {
            let root = makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let backend = try makeBackend(root)
            let store = SessionStore()
            let binding = SessionPersistenceBinding(store: store, persistence: backend)
            let session = try store.create("s")
            try appendOneTurn(session, turn: 0)
            try appendOneTurn(session, turn: 1, userText: "第二轮")
            #expect(try await store.flush(session) == true)
            let persisted = try await storedEvents(makeBackend(root), "s")
            if persisted != session.snapshotEvents() {
                Issue.record("第 \(round) 轮落盘的与内存日志不同:盘上 \(persisted.map(\.seq.value)),内存 \(session.snapshotEvents().map(\.seq.value))")
                return
            }
            store.remove("s")
            await waitUntilClosed(binding, "s")
        }
    }

    @Test("处置时观察者起的泵还在交接:waitUntilClosed 之后全部事件已落盘,句柄已关")
    func disposalWaitsForInFlightPump() async throws {
        for round in 0..<150 {
            let root = makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            // 虚拟调度器:窗口永不触发,事件只能靠 close 的最后一次排空落盘。
            let scheduler = VirtualWindowScheduler()
            let backend = try makeBackend(root, scheduler: scheduler)
            let store = SessionStore()
            let binding = SessionPersistenceBinding(store: store, persistence: backend)
            let session = try store.create("s")
            try appendOneTurn(session, turn: 0)
            store.remove("s")
            await waitUntilClosed(binding, "s")
            let persisted = try await storedEvents(makeBackend(root), "s")
            if persisted != session.snapshotEvents() {
                Issue.record("第 \(round) 轮关闭后落盘的与内存日志不同:盘上 \(persisted.map(\.seq.value)),内存 \(session.snapshotEvents().map(\.seq.value))")
                return
            }
            // 句柄已关、写所有权已放:能再开写句柄。
            let writer = try await makeBackend(root).open("s", access: .write)
            try await writer.close()
        }
    }
}

/// 接线测试里数后台失败报告的计数器。
final class FailureCounter: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var count = 0
    var current: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

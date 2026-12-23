import Foundation
import Testing
@testable import SessionCore

// 投影登记处与冷读:对照 DSH session/session-projection/src/index.ts。
// 热驱动、晚注册、共享登记的规矩、变更通知的抑制、snapshot 的键选择、检查点行与
// restoreFloor、冷读 restore 与 hydrate 的可用行判定,逐条覆盖。

// MARK: - 测试用的投影定义

/// 字面量构造 JSONValue 对象,给状态与视图的对照断言用(字典字面量直接定类型,推断不再跑偏)。
private func jobj(_ pairs: [String: JSONValue]) -> JSONValue {
    .object(pairs)
}

/// 数已提交事件数的投影:状态是纯数字,关心所有事件。
private struct CountingProjection: SessionProjectionDefinition {
    typealias State = Int
    static let key = "count"
    static let stateVersion = 1

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> Int { 0 }

    func apply(_ state: Int, event: SessionEvent) throws -> Int {
        state + 1
    }
}

/// 只关心 turn/start 的投影:其余事件原样返回传入的状态(DSH 的同引用规矩)。
private struct TurnStartsProjection: SessionProjectionDefinition {
    struct State: Sendable, Codable, Equatable {
        var started: [Int]
    }

    static let key = "turnStarts"
    static let stateVersion = 1

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State {
        State(started: [])
    }

    func apply(_ state: State, event: SessionEvent) throws -> State {
        guard case .turnStart(let data) = event.data else { return state }
        return State(started: state.started + [data.turn])
    }
}

/// 带视图、进摘要的投影:记轮数与步数,视图只出轮数。
private struct TurnCounter: SessionProjectionWiring {
    struct State: Sendable, Codable, Equatable {
        var turns: Int
        var steps: Int
    }

    struct View: Sendable, Codable, Equatable {
        var turns: Int
    }

    static let key = "turnCount"
    static let stateVersion = 2

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State {
        State(turns: 0, steps: 0)
    }

    func apply(_ state: State, event: SessionEvent) throws -> State {
        var next = state
        switch event.data {
        case .turnStart: next.turns += 1
        case .stepStart: next.steps += 1
        default: return state
        }
        return next
    }

    func view(_ state: State) -> View {
        View(turns: state.turns)
    }
}

/// 同形状但摘要排除的投影:进 snapshot、不进 summaryKeys(DSH 的 summary: false)。
private struct HiddenCounter: SessionProjectionWiring {
    typealias State = Int
    typealias View = Int
    static let key = "hiddenCount"
    static let stateVersion = 1
    static let summary = false

    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> Int { 0 }

    func apply(_ state: Int, event: SessionEvent) throws -> Int {
        guard case .stepStart = event.data else { return state }
        return state + 1
    }

    func view(_ state: Int) -> Int { state }
}

@Suite("投影登记处", .timeLimit(.minutes(1)))
struct ProjectionRegistryTests {
    /// 一套 store + 登记处 + 会话;登记处在会话创建之前接好,热驱动照常。
    private func makeWorld() throws -> (SessionStore, SessionProjectionRegistry, SessionLog) {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let session = try store.create("s")
        return (store, registry, session)
    }

    @Test("每条提交后立刻折:追加完马上能读到状态")
    func eagerDriveAfterAppend() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(CountingProjection())
        try appendTurnStart(session, turn: 0)
        try appendStepStart(session, turn: 0, step: 0)
        // 登记处级擦除读:状态已折到最新。
        let state = try registry.state(of: session, key: "count")
        #expect(state == .number(2))
        // 手柄读出具体类型。
        let handle = try registry.register(CountingProjection())
        #expect(try handle.stateOf(session) == 2)
    }

    @Test("晚注册的投影从头折整段日志")
    func lateRegistrationFoldsFullHistory() throws {
        let (_, registry, session) = try makeWorld()
        try appendTurnStart(session, turn: 0)
        try appendStepStart(session, turn: 0, step: 0)
        try appendStepEnd(session, turn: 0, step: 0)
        // 事件流过完才登记:第一次触碰时用 initialState 加整段日志构建。
        _ = try registry.register(TurnCounter())
        let snapshot = try registry.snapshot(session)
        #expect(snapshot.values["turnCount"] == jobj(["turns": .number(1)]))
        // 之后再追加,热驱动接着折。
        try appendTurnStart(session, turn: 1)
        let after = try registry.snapshot(session)
        #expect(after.values["turnCount"] == jobj(["turns": .number(2)]))
    }

    @Test("新会话的第一条事件也能折:格从空日志的初态起步")
    func firstEventDrivesFromInitialState() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(TurnStartsProjection())
        try appendTurnStart(session, turn: 7)
        let state = try registry.state(of: session, key: "turnStarts")
        #expect(state == JSONValue.object(["started": .array([.number(7)])]))
    }

    @Test("同 key 不同 stateVersion 注册抛错")
    func versionMismatchRejected() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(TurnCounter())
        struct TurnCounterV3: SessionProjectionWiring {
            typealias State = TurnCounter.State
            typealias View = TurnCounter.View
            static let key = "turnCount"
            static let stateVersion = 3
            static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State {
                State(turns: 0, steps: 0)
            }

            func apply(_ state: State, event: SessionEvent) throws -> State { state }
            func view(_ state: State) -> View { View(turns: state.turns) }
        }
        do {
            _ = try registry.register(TurnCounterV3())
            Issue.record("同 key 不同版本应当抛错")
        } catch let error as SessionError {
            #expect(error.description.contains("is already registered at stateVersion 2"))
            #expect(error.description.contains("refusing to share it with stateVersion 3"))
        } catch {
            Issue.record("错误的错误类型:\(error)")
        }
        // 拒绝之后原有单元照常工作。
        try appendTurnStart(session, turn: 0)
        #expect(try registry.state(of: session, key: "turnCount") == jobj(["turns": .number(1), "steps": .number(0)]))
    }

    @Test("同 key 的 summary 不一致也拒;一致则共享单元")
    func summaryMismatchRejectedSharingAllowed() throws {
        let (_, registry, session) = try makeWorld()
        let first = try registry.register(TurnCounter())
        struct SilentTurnCounter: SessionProjectionWiring {
            typealias State = TurnCounter.State
            typealias View = TurnCounter.View
            static let key = "turnCount"
            static let stateVersion = 2
            static let summary = false
            static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State {
                State(turns: 0, steps: 0)
            }

            func apply(_ state: State, event: SessionEvent) throws -> State { state }
            func view(_ state: State) -> View { View(turns: state.turns) }
        }
        #expect(throws: SessionError.self) {
            _ = try registry.register(SilentTurnCounter())
        }
        // 同 key 同版本同 summary:共享单元,引用计数加一。
        let second = try registry.register(TurnCounter())
        try appendTurnStart(session, turn: 0)
        #expect(try first.stateOf(session) == TurnCounter.State(turns: 1, steps: 0))
        #expect(try second.stateOf(session) == TurnCounter.State(turns: 1, steps: 0))
        // 撤掉一份引用还有活登记;撤到零之后 state(of:) 读不到了。
        first.cancel()
        try appendTurnStart(session, turn: 1)
        #expect(try second.stateOf(session) == TurnCounter.State(turns: 2, steps: 0))
        second.cancel()
        #expect(try registry.state(of: session, key: "turnCount") == nil)
        // 留住的手柄注销后仍可读,读还推进已释放的格。
        #expect(try second.stateOf(session) == TurnCounter.State(turns: 2, steps: 0))
    }

    @Test("apply 返回原状态时不发变更通知")
    func unchangedStateSuppressesNotifications() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(TurnCounter())
        let seen = Box<[ProjectionChange]>()
        _ = registry.onEventChanged { _, changes, _ in
            seen.set(changes)
        }
        let perKey = Box<[String]>()
        _ = registry.onChanged { _, key, _, _ in
            perKey.set((perKey.current ?? []) + [key])
        }
        // 不关心的事件:apply 原样返回传入的状态,不发任何通知。
        try appendStepEnd(session, turn: 0, step: 0)
        #expect(seen.current == nil)
        #expect(perKey.current == nil)
        // 关心的事件才发。
        try appendTurnStart(session, turn: 0)
        #expect((seen.current ?? []).map(\.key) == ["turnCount"])
        #expect(perKey.current == ["turnCount"])
    }

    @Test("状态变了但视图没变也不发通知")
    func changedStateWithSameViewSuppressesNotifications() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(InboxProjection())
        let session = try store.create("s")
        let handle = try registry.register(InboxProjection())
        let inbox = AgentInbox(session: session, readState: { try handle.stateOf(session) })
        let notified = Box<Bool>()
        _ = registry.onChanged { _, _, _, _ in
            notified.set(true)
        }
        let m1 = makeUser("第一条", id: "m1")
        try inbox.append(.nextTurn, m1)
        // 队列内容变了:发通知。
        #expect(notified.current == true)
        notified.set(false)
        // claim 读走一条:队列变,发通知。
        _ = try inbox.claim(.nextTurn, turn: 0)
        #expect(notified.current == true)
        notified.set(false)
        // step/start 只清 pending:状态变了,视图(队列)没变,不发通知。
        try appendStepStart(session, turn: 0, step: 0)
        #expect(notified.current == false)
    }

    @Test("snapshot 只算被选的键、只含有视图的投影;summary: false 不进摘要键集合")
    func snapshotKeySelectionAndSummaryKeys() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(TurnCounter())
        _ = try registry.register(HiddenCounter())
        _ = try registry.register(TurnStartsProjection())
        try appendTurnStart(session, turn: 0)
        try appendStepStart(session, turn: 0, step: 0)
        // 全量快照只含带视图的两个投影;无视图的 turnStarts 不进快照。
        let full = try registry.snapshot(session)
        #expect(Set(full.values.keys) == ["turnCount", "hiddenCount"])
        #expect(full.asOfSeq == 1)
        // 只选一个键就只算一个键。
        let selected = try registry.snapshot(session, keys: ["turnCount"])
        #expect(Set(selected.values.keys) == ["turnCount"])
        #expect(selected.values["turnCount"] == jobj(["turns": .number(1)]))
        // 未登记的键照 DSH 省略。
        let missing = try registry.snapshot(session, keys: ["nope"])
        #expect(missing.values.isEmpty)
        // 摘要键集合只收 summary 为 true 的带视图投影;hiddenCount 与 turnStarts 都不进。
        #expect(registry.summaryKeys() == ["turnCount"])
    }

    @Test("检查点行的形状:ver、seq、val,空日志 seq 是 -1")
    func checkpointRowShape() throws {
        let (_, registry, session) = try makeWorld()
        _ = try registry.register(TurnCounter())
        let empty = try registry.checkpoint(session)
        #expect(empty["turnCount"]?.ver == 2)
        #expect(empty["turnCount"]?.seq == -1)
        #expect(empty["turnCount"]?.val == jobj(["turns": .number(0), "steps": .number(0)]))
        try appendTurnStart(session, turn: 0)
        try appendStepStart(session, turn: 0, step: 0)
        let rows = try registry.checkpoint(session)
        #expect(rows["turnCount"]?.seq == 1)
        #expect(rows["turnCount"]?.val == jobj(["turns": .number(1), "steps": .number(1)]))
    }

    @Test("restoreFloor 取最低可用水位之下一条;行缺或版本不匹配拉回 0;没有活单元是 nil")
    func restoreFloorValues() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let turnHandle = try registry.register(TurnCounter())
        let hiddenHandle = try registry.register(HiddenCounter())
        // 两行都可用:floor = min(seq+1) - 1。
        let bothUsable: ProjectionCheckpoint = [
            "turnCount": ProjectionCheckpointRow(ver: 2, seq: 4, val: .null),
            "hiddenCount": ProjectionCheckpointRow(ver: 1, seq: 7, val: .null),
        ]
        #expect(registry.restoreFloor(bothUsable)?.value == 4)
        // 一行版本不匹配:该键拉回 0,floor 取最小。
        let mismatched: ProjectionCheckpoint = [
            "turnCount": ProjectionCheckpointRow(ver: 9, seq: 4, val: .null),
            "hiddenCount": ProjectionCheckpointRow(ver: 1, seq: 7, val: .null),
        ]
        #expect(registry.restoreFloor(mismatched)?.value == 0)
        // 检查点全空:floor 0(每键都要从头折)。
        #expect(registry.restoreFloor([:])?.value == 0)
        // 登记全部释放后没有活单元:不需要读,nil。
        turnHandle.cancel()
        hiddenHandle.cancel()
        #expect(registry.restoreFloor(bothUsable) == nil)
    }
}

@Suite("冷读 restore 与 hydrate", .timeLimit(.minutes(1)))
struct ProjectionRestoreTests {
    /// 两条轮的日志,events[0..3] 是中段切口(每轮:turn/start、step/start、step/end、turn/end)。
    private func makeEvents() throws -> [SessionEvent] {
        let log = try SessionLog(id: "cold")
        try appendTurnStart(log, turn: 0)
        try appendStepStart(log, turn: 0, step: 0)
        try appendStepEnd(log, turn: 0, step: 0)
        try appendTurnEnd(log, turn: 0)
        try appendTurnStart(log, turn: 1)
        try appendStepStart(log, turn: 1, step: 0)
        try appendStepEnd(log, turn: 1, step: 0)
        try appendTurnEnd(log, turn: 1)
        return log.snapshotEvents()
    }

    private func manualRow(_ state: TurnCounter.State, seq: Int) throws -> ProjectionCheckpointRow {
        ProjectionCheckpointRow(ver: 2, seq: seq, val: try ProjectionJSON.encode(state))
    }

    private func foldAll(_ events: [SessionEvent]) throws -> TurnCounter.State {
        var state = TurnCounter.initialState(header: SessionHeader(id: "cold", createdAt: 0), inheritedEventCount: SessionLogOffset(unvalidated: 0))
        let definition = TurnCounter()
        for event in events {
            state = try definition.apply(state, event: event)
        }
        return state
    }

    @Test("ver 匹配且 seq 在界内时从行水位之后接着折,结果与从头折逐项相等")
    func restoreResumesFromUsableRow() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        let events = try makeEvents()
        let header = SessionHeader(id: "cold", createdAt: 0)
        // 中段切口:折到 seq 2(前三个事件)垫底。
        var mid = TurnCounter.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        let definition = TurnCounter()
        for event in events[0...2] {
            mid = try definition.apply(mid, event: event)
        }
        let checkpoint = ["turnCount": try manualRow(mid, seq: 2)]
        // 恢复 flooring 之后的事件(比行水位晚一条开始)。
        let floor = try SessionLogOffset(registry.restoreFloor(checkpoint)!.value)
        let tail = Array(events[floor.value...])
        let restored = try registry.restore(checkpoint, events: tail, baseSeq: floor,
                                            header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        let expected = try foldAll(events)
        let expectedJSON = try ProjectionJSON.encode(expected)
        #expect(restored.snapshot.asOfSeq == 7)
        #expect(restored.snapshot.values["turnCount"] == jobj(["turns": .number(2)]))
        #expect(restored.checkpoint["turnCount"]?.seq == 7)
        #expect(restored.checkpoint["turnCount"]?.val == expectedJSON)
        #expect(restored.checkpoint["turnCount"]?.ver == 2)
    }

    @Test("ver 不匹配的行丢弃、从头折;baseSeq 为 0 时不抛错")
    func versionMismatchedRowFoldsFromScratch() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        let events = try makeEvents()
        let header = SessionHeader(id: "cold", createdAt: 0)
        let stale = ProjectionCheckpointRow(ver: 1, seq: 2, val: try ProjectionJSON.encode(TurnCounter.State(turns: 99, steps: 99)))
        let restored = try registry.restore(["turnCount": stale], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                            header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        let expected = try foldAll(events)
        let expectedJSON = try ProjectionJSON.encode(expected)
        #expect(restored.checkpoint["turnCount"]?.val == expectedJSON)
        #expect(restored.snapshot.values["turnCount"] == jobj(["turns": .number(2)]))
    }

    @Test("行水位越过供给的日志尾视为不可用,从初态重折")
    func rowBeyondEndIsUnusable() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        let events = try makeEvents()
        let header = SessionHeader(id: "cold", createdAt: 0)
        // 行声称折到 seq 42,供给的尾只到 7:丢弃该行,baseSeq 0 时从头折而不是抛错。
        let row = ProjectionCheckpointRow(ver: 2, seq: 42, val: .null)
        let restored = try registry.restore(["turnCount": row], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                            header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        let expected = try foldAll(events)
        let expectedJSON = try ProjectionJSON.encode(expected)
        #expect(restored.checkpoint["turnCount"]?.val == expectedJSON)
    }

    @Test("baseSeq > 0 而行不可用时抛错,要求从 seq 0 重读")
    func unusableRowWithPositiveBaseThrows() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        let events = try makeEvents()
        let header = SessionHeader(id: "cold", createdAt: 0)
        let stale = ProjectionCheckpointRow(ver: 1, seq: 2, val: .null)
        do {
            _ = try registry.restore(["turnCount": stale], events: Array(events[3...]), baseSeq: SessionLogOffset(unvalidated: 3),
                                     header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
            Issue.record("行不可用而 baseSeq > 0 应当抛错")
        } catch let error as SessionError {
            #expect(error.description.contains("cannot restore from seq 3"))
            #expect(error.description.contains("re-read from seq 0"))
        } catch {
            Issue.record("错误的错误类型:\(error)")
        }
    }

    @Test("供给的事件序号有缺口时抛错")
    func restoreAcrossMissingSeqThrows() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        var events = try makeEvents()
        events.remove(at: 3) // 缺 seq 3,后面整体错位
        do {
            _ = try registry.restore([:], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                     header: SessionHeader(id: "cold", createdAt: 0),
                                     inheritedEventCount: SessionLogOffset(unvalidated: 0))
            Issue.record("缺口应当抛错")
        } catch let error as SessionError {
            #expect(error.description.contains("cannot restore across missing seq"))
        } catch {
            Issue.record("错误的错误类型:\(error)")
        }
    }

    @Test("viewCheckpoint 只出 ver 匹配的键;版本不匹配、解不开、未登记的行缺席")
    func viewCheckpointFiltersRows() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(TurnCounter())
        _ = try registry.register(HiddenCounter())
        let good = ProjectionCheckpointRow(ver: 2, seq: 3, val: jobj(["turns": .number(5), "steps": .number(2)]))
        let stale = ProjectionCheckpointRow(ver: 9, seq: 3, val: .number(9))
        let garbage = ProjectionCheckpointRow(ver: 1, seq: 3, val: .string("not-a-number"))
        let values = try registry.viewCheckpoint([
            "turnCount": good, "hiddenCount": garbage, "unknownKey": stale,
        ])
        let expectedView = jobj(["turns": .number(5)])
        #expect(values == ["turnCount": expectedView])
    }

    @Test("hydrate 把恢复出的状态装到会话上,之后的追加只推进一次;已到位时直接出视图")
    func hydrateInstallsAndReusesCells() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let events = try makeEvents()
        // hydrate 的会话必须真的拥有恢复的前缀:种子就是这 8 条事件。
        let session = try store.create("s", seed: events)
        let handle = try registry.register(TurnCounter())
        let checkpoint = try registry.restore([:], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                              header: session.header, inheritedEventCount: session.inheritedEventCount).checkpoint
        // 第一次 hydrate:格缺,走 restore 并安装。
        let first = try registry.hydrate(session, checkpoint: checkpoint, events: events,
                                         baseSeq: SessionLogOffset(unvalidated: 0))
        #expect(first.asOfSeq == 7)
        #expect(first.values["turnCount"] == jobj(["turns": .number(2)]))
        // 第二次 hydrate 同一切口:全部格已到位,直接出视图。
        let again = try registry.hydrate(session, checkpoint: checkpoint, events: events,
                                         baseSeq: SessionLogOffset(unvalidated: 0))
        #expect(again == first)
        // 之后往会话追加:热驱动只推进新的一条,不重放已安装的前缀。
        try appendTurnStart(session, turn: 2)
        #expect(try handle.stateOf(session) == TurnCounter.State(turns: 3, steps: 2))
    }

    @Test("restore 与从头热折的结果一致")
    func restoreMatchesLiveFold() throws {
        let store = SessionStore()
        let hot = SessionProjectionRegistry(store: store)
        let session = try store.create("hot")
        _ = try hot.register(TurnCounter())
        try appendTurnStart(session, turn: 0)
        try appendStepStart(session, turn: 0, step: 0)
        try appendTurnEnd(session, turn: 0)
        let cold = SessionProjectionRegistry(store: SessionStore())
        _ = try cold.register(TurnCounter())
        let events = session.snapshotEvents()
        let restored = try cold.restore([:], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                        header: session.header, inheritedEventCount: session.inheritedEventCount)
        let hotValues = try hot.snapshot(session).values
        #expect(restored.snapshot.values == hotValues)
    }
}

@Suite("收件口投影的四条规矩", .timeLimit(.minutes(1)))
struct InboxProjectionRulesTests {
    private let projection = InboxProjection()
    private let header = SessionHeader(id: "s", createdAt: 0)

    private func event(_ seq: Int, _ splice: InboxSplice) throws -> SessionEvent {
        SessionEvent(seq: try SessionSeq(seq), time: 0, data: .agentInboxSpliced(splice))
    }

    private func fold(_ state: InboxProjectionState, _ event: SessionEvent) throws -> InboxProjectionState {
        try projection.apply(state, event: event)
    }

    private func appended(_ state: InboxProjectionState, _ splice: InboxSplice, seq: Int = 0) throws -> InboxProjectionState {
        try fold(state, try event(seq, splice))
    }

    @Test("规矩一:只移除、没带 outcome 的是读走,移除的进 pending")
    func removalWithoutOutcomeRecordsClaim() throws {
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        var state = InboxProjectionState(queues: InboxQueues(nextTurn: [m1, m2]))
        state = try appended(state, InboxSplice(target: .nextTurn, start: 0, removedCount: 2, inserted: []))
        #expect(state.queues.nextTurn.isEmpty)
        #expect(state.claim.pending.map(\.id) == ["m1", "m2"])
        #expect(state.claim.interrupted.isEmpty)
        // 插入-only 的 splice 不动 claim。
        let m3 = makeUser("三", id: "m3")
        state = try appended(state, InboxSplice(target: .nextTurn, start: 0, inserted: [m3]))
        #expect(state.claim.pending.map(\.id) == ["m1", "m2"])
        #expect(state.queues.nextTurn.map(\.id) == ["m3"])
    }

    @Test("规矩一:outcome 为 canceled 的从两份名单去掉,同一条又插回来的除外")
    func cancellationRemovesFromClaimLists() throws {
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        // 从 next-step 作废 m2(没有插回):pending 与 interrupted 两份名单都清掉 m2。
        var state = InboxProjectionState(
            queues: InboxQueues(nextStep: [m2]),
            claim: InboxClaimLists(pending: [m1, m2], interrupted: [m2]),
        )
        state = try appended(state, InboxSplice(target: .nextStep, start: 0, removedCount: 1,
                                                inserted: [], outcome: .canceled))
        #expect(state.queues.nextStep.isEmpty)
        #expect(state.claim.pending.map(\.id) == ["m1"])
        #expect(state.claim.interrupted.isEmpty)
        // 从队列作废 m1 又把 m1 插回来:m1 不从名单里去掉。
        var keep = InboxProjectionState(
            queues: InboxQueues(nextTurn: [m1]),
            claim: InboxClaimLists(pending: [m1, m2], interrupted: []),
        )
        keep = try appended(keep, InboxSplice(target: .nextTurn, start: 0, removedCount: 1,
                                              inserted: [m1], outcome: .canceled), seq: 1)
        #expect(keep.claim.pending.map(\.id) == ["m1", "m2"])
        #expect(keep.queues.nextTurn.map(\.id) == ["m1"])
    }

    @Test("规矩二:step/start 清空 pending;本来就空时原样返回传入的状态")
    func stepStartSettlesPending() throws {
        let m1 = makeUser("一", id: "m1")
        var state = InboxProjectionState(claim: InboxClaimLists(pending: [m1]))
        state = try fold(state, SessionEvent(seq: try SessionSeq(0), time: 0, data: .stepStart(StepStartData(turn: 0, step: 0))))
        #expect(state.claim.pending.isEmpty)
        // 已空时返回原状态:与传入值相等(== 是 DSH 同引用的对应物)。
        let same = try fold(state, SessionEvent(seq: try SessionSeq(1), time: 0, data: .stepStart(StepStartData(turn: 0, step: 1))))
        #expect(same == state)
        // interrupted 名单不受 step/start 影响。
        var withInterrupted = InboxProjectionState(claim: InboxClaimLists(interrupted: [m1]))
        withInterrupted = try fold(withInterrupted, SessionEvent(seq: try SessionSeq(2), time: 0, data: .stepStart(StepStartData(turn: 0, step: 0))))
        #expect(withInterrupted.claim.interrupted.map(\.id) == ["m1"])
    }

    @Test("规矩三:turn/end 清 pending,原因是 interrupted 时转成 interrupted,否则清空")
    func turnEndSettlesClaim() throws {
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        // interrupted 轮:pending 转入 interrupted 名单。
        var state = InboxProjectionState(claim: InboxClaimLists(pending: [m1]))
        state = try fold(state, SessionEvent(seq: try SessionSeq(0), time: 0,
                                             data: .turnEnd(TurnEndData(turn: 0, reason: .interrupted))))
        #expect(state.claim.pending.isEmpty)
        #expect(state.claim.interrupted.map(\.id) == ["m1"])
        // 正常收尾:两份都清。
        var done = InboxProjectionState(claim: InboxClaimLists(pending: [m1], interrupted: [m2]))
        done = try fold(done, SessionEvent(seq: try SessionSeq(1), time: 0,
                                           data: .turnEnd(TurnEndData(turn: 0, reason: .completed))))
        #expect(done.claim.pending.isEmpty && done.claim.interrupted.isEmpty)
        // 本来就空:原样返回传入的状态。
        let idle = try fold(done, SessionEvent(seq: try SessionSeq(2), time: 0,
                                               data: .turnEnd(TurnEndData(turn: 1, reason: .blocked))))
        #expect(idle == done)
    }

    @Test("规矩四:session/end-seed 带 inherited: true 时两份名单都清,其余不清")
    func inheritedSeedClearsBothLists() throws {
        let m1 = makeUser("一", id: "m1")
        var state = InboxProjectionState(claim: InboxClaimLists(pending: [m1], interrupted: [m1]))
        state = try fold(state, SessionEvent(seq: try SessionSeq(0), time: 0,
                                             data: .sessionEndSeed(SessionEndSeedData(inherited: true))))
        #expect(state.claim.pending.isEmpty && state.claim.interrupted.isEmpty)
        // 不带 inherited 的标记不清名单。
        var kept = InboxProjectionState(claim: InboxClaimLists(pending: [m1]))
        kept = try fold(kept, SessionEvent(seq: try SessionSeq(1), time: 0,
                                           data: .sessionEndSeed(SessionEndSeedData(inherited: nil))))
        #expect(kept.claim.pending.map(\.id) == ["m1"])
        // 其他事件一律不动收件口。
        let untouched = try fold(kept, SessionEvent(seq: try SessionSeq(2), time: 0,
                                                    data: .turnStart(TurnStartData(turn: 0))))
        #expect(untouched == kept)
    }

    @Test("两格出现重复 id 抛错,文本带会话序号与消息身份")
    func duplicateIDRejected() throws {
        let m1 = makeUser("一", id: "m1")
        let dup = makeUser("重复", id: "m1")
        let state = InboxProjectionState(queues: InboxQueues(nextTurn: [m1]))
        do {
            _ = try appended(state, InboxSplice(target: .nextStep, start: 0, inserted: [dup]), seq: 5)
            Issue.record("重复 id 应当抛错")
        } catch let error as SessionError {
            #expect(error.description.contains("invalid persisted inbox splice at session seq 5"))
            #expect(error.description.contains("message \"m1\" is already pending"))
        } catch {
            Issue.record("错误的错误类型:\(error)")
        }
    }

    @Test("非法坐标抛错:负数、越界、start + removedCount 越界、负 removedCount")
    func invalidCoordinatesRejected() throws {
        let m1 = makeUser("一", id: "m1")
        let state = InboxProjectionState(queues: InboxQueues(nextTurn: [m1]))
        let badSplices: [InboxSplice] = [
            InboxSplice(target: .nextTurn, start: -1, inserted: []),
            InboxSplice(target: .nextTurn, start: 2, inserted: []),
            InboxSplice(target: .nextTurn, start: 0, removedCount: 2, inserted: []),
            InboxSplice(target: .nextTurn, start: 1, removedCount: 1, inserted: []),
            InboxSplice(target: .nextTurn, start: 0, removedCount: -1, inserted: []),
        ]
        for (index, splice) in badSplices.enumerated() {
            do {
                _ = try appended(state, splice, seq: index)
                Issue.record("坐标非法的 splice 应当抛错:\(splice)")
            } catch let error as SessionError {
                #expect(error.description.contains("invalid persisted inbox splice at session seq \(index)"))
            } catch {
                Issue.record("错误的错误类型:\(error)")
            }
        }
    }
}

import Foundation
import Testing
@testable import SessionCore

// 收件口命令外壳:对照 DSH core/agent-loop/src/inbox.ts 的 ReactLoopInbox(:138-318)。
// 每次改动一条事件、claim 与 clear 的次序、returnClaims 的作废标记、restoreInterrupted 的
// 回放、replace/remove 的存在性、mutate 的归一化、崩溃恢复走一遍。

@Suite("收件口命令外壳", .timeLimit(.minutes(5)))
struct AgentInboxTests {
    /// store + 登记处 + 收件口投影 + 会话 + 命令外壳的最小接线。
    private func makeWorld(notifications: AgentInboxNotifications = AgentInboxNotifications()) throws -> (SessionStore, SessionLog, AgentInbox) {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let handle = try registry.register(InboxProjection())
        let session = try store.create("s")
        let inbox = AgentInbox(session: session, handle: handle, notifications: notifications)
        return (store, session, inbox)
    }

    /// 日志里的 agent/inbox/spliced 载荷,按序。
    private func splices(_ session: SessionLog) -> [InboxSplice] {
        session.snapshotEvents().compactMap {
            if case .agentInboxSpliced(let splice) = $0.data { return splice }
            return nil
        }
    }

    @Test("每次改动都是一条 agent/inbox/spliced 事件,载荷是归一化后的形状")
    func everyChangeIsOneEvent() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        try inbox.append(.nextTurn, m1)
        try inbox.prepend(.nextStep, m2)
        try inbox.remove(messageId: "m2")
        #expect(try inbox.hasPending == true)
        let spliced = splices(session)
        #expect(spliced.count == 3)
        #expect(spliced[0] == InboxSplice(target: .nextTurn, start: 0, inserted: [m1]))
        #expect(spliced[1] == InboxSplice(target: .nextStep, start: 0, inserted: [m2]))
        // remove 走的是作废路径:带 outcome: canceled。
        #expect(spliced[2] == InboxSplice(target: .nextStep, start: 0, removedCount: 1, inserted: [], outcome: .canceled))
    }

    @Test("claim 取走全部 next-step 加 next-turn 队首一条,逐条发 claimed")
    func claimTakesAllNextStepPlusOneTurn() throws {
        let notified = Box<[(String, Int)]>()
        let (_, _, inbox) = try makeWorld(notifications: AgentInboxNotifications(claimed: { message, turn in
            notified.set((notified.current ?? []) + [(message.id, turn)])
        }))
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        let m3 = makeUser("三", id: "m3")
        let m4 = makeUser("四", id: "m4")
        try inbox.append(.nextStep, m1)
        try inbox.append(.nextStep, m2)
        try inbox.append(.nextTurn, m3)
        try inbox.append(.nextTurn, m4)
        let claimed = try inbox.claim(.nextTurn, turn: 5)
        #expect(claimed.map(\.id) == ["m1", "m2", "m3"])
        #expect(try inbox.nextStep.isEmpty)
        #expect(try inbox.nextTurn.map(\.id) == ["m4"])
        #expect(notified.current?.map { "\($0.0)#\($0.1)" } == ["m1#5", "m2#5", "m3#5"])
        // target 为 next-step 时不吃 next-turn 的队首。
        try inbox.append(.nextStep, m1)
        let stepOnly = try inbox.claim(.nextStep, turn: 6)
        #expect(stepOnly.map(\.id) == ["m1"])
        #expect(try inbox.nextTurn.map(\.id) == ["m4"])
    }

    @Test("clear() 先清 next-step 再清 next-turn,各记一条 canceled 事件并逐条发 discarded")
    func clearCancelsBothQueuesInOrder() throws {
        let discarded = Box<[String]>()
        let inserted = Box<[String]>()
        let (_, session, inbox) = try makeWorld(notifications: AgentInboxNotifications(
            inserted: { message in inserted.set((inserted.current ?? []) + [message.id]) },
            discarded: { message in discarded.set((discarded.current ?? []) + [message.id]) },
        ))
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        try inbox.append(.nextStep, m1)
        try inbox.append(.nextTurn, m2)
        try inbox.clear()
        #expect(try inbox.hasPending == false)
        let spliced = splices(session)
        // 前两条是收下输入;clear 补两条作废事件:先 next-step 后 next-turn,都带 outcome: canceled。
        #expect(spliced.count == 4)
        #expect(spliced[2].target == .nextStep)
        #expect(spliced[2].outcome == .canceled)
        #expect(spliced[3].target == .nextTurn)
        #expect(spliced[3].outcome == .canceled)
        // 通知:入列的两条 inserted,作废的两条 discarded。
        #expect(inserted.current == ["m1", "m2"])
        #expect(discarded.current == ["m1", "m2"])
    }

    @Test("claim 的事件不带 outcome,投影把读走的记进 pending")
    func claimRecordedInProjection() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        try inbox.append(.nextTurn, m1)
        _ = try inbox.claim(.nextTurn, turn: 0)
        let spliced = splices(session)
        // 第一条是收下输入,第二条是读走:读走不带 outcome、记移除条数。
        #expect(spliced.count == 2)
        #expect(spliced[1].outcome == nil)
        #expect(spliced[1].removedCount == 1)
        // 读走结算的投影状态走 turn/end:pending 清空之后队列与名单都空。
        try appendTurnEnd(session, turn: 0)
        #expect(try inbox.hasPending == false)
    }

    @Test("returnClaims 把读走的批放回 next-turn 队首;被 clear() 作废过后不再放回")
    func returnClaimsRespectsClearMarker() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        try inbox.append(.nextTurn, m1)
        _ = try inbox.claim(.nextTurn, turn: 0)
        // 轮在 step/start 之前结束:把读走的放回队首。
        try inbox.returnClaims()
        #expect(try inbox.nextTurn.map(\.id) == ["m1"])
        // 再走一遍完整的 claim → clear → returnClaims:作废过的不放回。
        _ = try inbox.claim(.nextTurn, turn: 1)
        try inbox.append(.nextTurn, m2)
        try inbox.clear()
        try inbox.returnClaims()
        #expect(try inbox.nextTurn.isEmpty)
        #expect(try inbox.nextStep.isEmpty)
        // 正常收尾(turn/end)结算 pending,放不回也无妨。
        try appendTurnEnd(session, turn: 1)
        try inbox.returnClaims()
        #expect(try inbox.nextTurn.isEmpty)
    }

    @Test("restoreInterrupted 把被打断的轮留下的放回 next-turn 队首,已在队列里的跳过")
    func restoreInterruptedRequeuesAtHeadSkippingQueued() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        try inbox.append(.nextTurn, m1)
        try appendTurnStart(session, turn: 0)
        _ = try inbox.claim(.nextTurn, turn: 0)
        // 崩溃恢复:开放轮由补收尾关上(interrupted)。
        for closer in interruptedTurnClosers(session.snapshotEvents()) {
            try session.append(closer.data)
        }
        // 投影里 m1 已从 pending 转入 interrupted 名单。
        #expect(try inbox.nextTurn.isEmpty)
        // 恢复:m1 回到队首。
        try inbox.restoreInterrupted()
        #expect(try inbox.nextTurn.map(\.id) == ["m1"])
        // 已在队列里的不再重复插:同一条又插回队列之后,恢复不产生事件、队列不变。
        _ = try inbox.claim(.nextTurn, turn: 1)
        for closer in interruptedTurnClosers(session.snapshotEvents()) {
            try session.append(closer.data)
        }
        try inbox.append(.nextTurn, m1)
        let eventsBefore = session.seq.value
        try inbox.restoreInterrupted()
        #expect(try inbox.nextTurn.map(\.id) == ["m1"])
        #expect(session.seq.value == eventsBefore)
        // 队里已有别的输入时,恢复的那条排到最前。
        try inbox.append(.nextTurn, m2)
        _ = try inbox.claim(.nextTurn, turn: 2)
        for closer in interruptedTurnClosers(session.snapshotEvents()) {
            try session.append(closer.data)
        }
        try inbox.restoreInterrupted()
        #expect(try inbox.nextTurn.map(\.id) == ["m1", "m2"])
    }

    @Test("replace / remove 对不存在的 id 返回 false 且不产生事件;存在时返回 true")
    func replaceAndRemoveExistence() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        try inbox.append(.nextTurn, m1)
        let eventsAfterAppend = session.seq.value
        let replacement = makeUser("换掉的", id: "m1x")
        #expect(try inbox.replace(messageId: "nope", newMessage: replacement) == false)
        #expect(try inbox.remove(messageId: "nope") == false)
        #expect(session.seq.value == eventsAfterAppend)
        #expect(try inbox.replace(messageId: "m1", newMessage: replacement) == true)
        #expect(try inbox.nextTurn.map(\.id) == ["m1x"])
        #expect(try inbox.remove(messageId: "m1x") == true)
        #expect(try inbox.nextTurn.isEmpty)
    }

    @Test("mutate 的归一化:负数 start 从队尾数、越界夹住,deleteCount 夹进界内,空操作不发事件")
    func mutateNormalizesBounds() throws {
        let (_, session, inbox) = try makeWorld()
        let a = makeUser("a", id: "a")
        let b = makeUser("b", id: "b")
        let c = makeUser("c", id: "c")
        let x = makeUser("x", id: "x")
        try inbox.append(.nextTurn, a)
        try inbox.append(.nextTurn, b)
        try inbox.append(.nextTurn, c)
        // 负数 start 从队尾数:-1 指最后一条。
        let removed = try inbox.splice(.nextTurn, -1, 1, [])
        #expect(removed.map(\.id) == ["c"])
        #expect(splices(session).last?.start == 2)
        // 越界 start 夹到队尾,deleteCount 相应为 0:空操作,不发事件。
        let noEvent = session.seq.value
        #expect(try inbox.splice(.nextTurn, 10, 5, []).isEmpty)
        #expect(session.seq.value == noEvent)
        // 负数 deleteCount 夹到 0:空操作。
        #expect(try inbox.splice(.nextTurn, 0, -5, []).isEmpty)
        #expect(session.seq.value == noEvent)
        // 越界 deleteCount 夹到余下长度。
        let removedTail = try inbox.splice(.nextTurn, 1, 99, [])
        #expect(removedTail.map(\.id) == ["b"])
        // 负数越界到队首之前的 start 夹到 0,只插入。
        let inserted = try inbox.splice(.nextTurn, -100, 0, [x])
        #expect(inserted.isEmpty)
        #expect(try inbox.nextTurn.map(\.id) == ["x", "a"])
        let last = splices(session).last
        #expect(last?.start == 0)
        #expect(last?.removedCount == nil)
        #expect(last?.outcome == nil)
    }

    @Test("重复身份的追加抛错且不落日志")
    func duplicateAppendRejectedBeforeLog() throws {
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        try inbox.append(.nextTurn, m1)
        let dup = makeUser("重复", id: "m1")
        #expect(throws: SessionError.self) {
            try inbox.append(.nextStep, dup)
        }
        #expect(splices(session).count == 1)
    }

    @Test("崩溃恢复走一遍:开着的轮读走输入,补收尾关轮,restoreInterrupted 后输入回到队首")
    func crashRecoveryRequeuesClaimedInput() throws {
        let inserted = Box<[String]>()
        let (_, session, inbox) = try makeWorld(notifications: AgentInboxNotifications(
            inserted: { message in inserted.set((inserted.current ?? []) + [message.id]) },
        ))
        let m1 = makeUser("一", id: "m1")
        // 收下输入,开轮,读走(读走发生在轮内、step/start 之前)。
        try inbox.append(.nextTurn, m1)
        try appendTurnStart(session, turn: 0)
        let claimed = try inbox.claim(.nextTurn, turn: 0)
        #expect(claimed.map(\.id) == ["m1"])
        // 崩溃:开放轮由 interruptedTurnClosers 补出 turn/end{interrupted}(没有开步,只关轮)。
        let closers = interruptedTurnClosers(session.snapshotEvents())
        #expect(closers.count == 1)
        for closer in closers {
            try session.append(closer.data)
        }
        if case .turnEnd(let data) = closers[0].data {
            #expect(data.reason == .interrupted)
        } else {
            Issue.record("补收尾应当是 turn/end")
        }
        // 投影里 m1 在 interrupted 名单;restoreInterrupted 把它放回 next-turn 队首并逐条发 inserted。
        try inbox.restoreInterrupted()
        #expect(try inbox.nextTurn.map(\.id) == ["m1"])
        #expect(inserted.current == ["m1", "m1"])
        // 日志里能看到恢复的那条 splice。
        let spliced = splices(session)
        #expect(spliced.last == InboxSplice(target: .nextTurn, start: 0, inserted: [m1]))
    }

    @Test("步开了以后读走的插话:已经入账的不再放回(放回去会入账两次);读走了还没入账的照旧放回")
    func restoreSkipsRecordedClaims() throws {
        // 两条都入了账之后进程退出:一条都不放回,也不记事件
        let (_, session, inbox) = try makeWorld()
        let m1 = makeUser("一", id: "m1")
        let m2 = makeUser("二", id: "m2")
        try inbox.append(.nextStep, m1)
        try inbox.append(.nextStep, m2)
        try appendTurnStart(session, turn: 1)
        try session.append(.stepStart(StepStartData(turn: 1, step: 1)))
        #expect(try inbox.claim(.nextStep, turn: 1).map(\.id) == ["m1", "m2"])
        try session.append(.userMessage(m1), surfaceOp: .append)
        try session.append(.userMessage(m2), surfaceOp: .append)
        for closer in interruptedTurnClosers(session.snapshotEvents()) {
            try session.append(closer.data)
        }
        let eventsBefore = session.seq.value
        try inbox.restoreInterrupted()
        #expect(try inbox.nextTurn.isEmpty)
        #expect(session.seq.value == eventsBefore)

        // 第一条入账了,进程在第二条入账之前退出:只放回没入账的那条
        let (_, later, inbox2) = try makeWorld()
        try inbox2.append(.nextStep, m1)
        try inbox2.append(.nextStep, m2)
        try appendTurnStart(later, turn: 1)
        try later.append(.stepStart(StepStartData(turn: 1, step: 1)))
        _ = try inbox2.claim(.nextStep, turn: 1)
        try later.append(.userMessage(m1), surfaceOp: .append)
        for closer in interruptedTurnClosers(later.snapshotEvents()) {
            try later.append(closer.data)
        }
        try inbox2.restoreInterrupted()
        #expect(try inbox2.nextTurn.map(\.id) == ["m2"])
    }
}

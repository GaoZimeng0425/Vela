import Foundation
import Testing
@testable import SessionCore

// 分叉与登记处:对照 DSH core/session/src/index.ts 的 SessionStore 与 fork.ts。
// 取含边界的前缀、inheritedEventCount、isSeeded、end-seed 标记的位置;
// 活跃登记、创建播报否决、移除、flush、消息投影登记。

@Suite("分叉", .timeLimit(.minutes(5)))
struct ForkTests {
    @Test("fork 取含边界的前缀;inheritedEventCount、isSeeded、标记紧跟边界;子会话可续写")
    func forkTakesPrefixAndMarksCut() throws {
        let store = SessionStore()
        let parent = try store.create("parent")
        try appendOneTurn(parent, turn: 0)
        try appendOneTurn(parent, turn: 1, userText: "第二条")
        let events = parent.snapshotEvents()
        #expect(events.count == 20)
        // 边界取第一轮的 turn/end(seq 9):前缀 0..9 共 10 条。
        let child = try store.fork(.log(parent), boundary: events[9].seq, childSessionId: "child")
        #expect(child.header.isSeeded == true)
        #expect(child.inheritedEventCount.value == 10)
        #expect(child.firstLiveSeq.value == 11)
        #expect(child.firstLifecycleSeq.value == 10)
        let childEvents = child.snapshotEvents()
        #expect(childEvents.count == 11)
        #expect(childEvents[10].type == "session/end-seed")
        guard case .sessionEndSeed(let marker) = childEvents[10].data else { return }
        #expect(marker.inherited == true)
        // 前缀逐条等于父日志前 10 条;平衡的父日志不产生合成收尾。
        #expect(Array(childEvents[0..<10]) == Array(events[0..<10]))
        // 子会话接着写,seq 接排。
        let first = try appendTurnStart(child, turn: 0)
        #expect(first.seq.value == 11)
        #expect(child.ownEvents().map(\.seq) == [SessionSeq(unvalidated: 10), first.seq])
        #expect(child.isOwnSeq(seq: first.seq))
        #expect(!child.isOwnSeq(seq: events[0].seq))
    }

    @Test("空源分出空孩子:isSeeded、继承数为 0、构造期在切点补标记")
    func forkEmptySource() throws {
        let store = SessionStore()
        let empty = try store.create("empty")
        let child = try store.fork(.log(empty), childSessionId: "child")
        #expect(child.header.isSeeded == true)
        #expect(child.inheritedEventCount.value == 0)
        let events = child.snapshotEvents()
        #expect(events.count == 1)
        #expect(events[0].type == "session/end-seed")
        guard case .sessionEndSeed(let marker) = events[0].data else { return }
        #expect(marker.inherited == true)
    }

    @Test("fork 只给继承前缀时,构造期在同一位置补子会话自己的标记")
    func constructorSuppliesMarkerForBareSeed() throws {
        let store = SessionStore()
        let parent = try store.create("parent")
        try appendOneTurn(parent, turn: 0)
        let events = parent.snapshotEvents()
        #expect(events.count == 10)
        let prefix = Array(events[0...9])
        let child = try SessionLog(id: "child", seed: prefix,
                                   header: SessionHeader(id: "child", createdAt: 1, isSeeded: true),
                                   inheritedEventCount: try SessionLogOffset(10))
        let childEvents = child.snapshotEvents()
        #expect(childEvents.count == 11)
        #expect(childEvents[10].type == "session/end-seed")
        guard case .sessionEndSeed(let marker) = childEvents[10].data else { return }
        #expect(marker.inherited == true)
    }

    @Test("fork 的分叉错误:子 id 已占用、边界越界、来源找不到、来源不是活实例")
    func forkErrors() throws {
        let store = SessionStore()
        let parent = try store.create("parent")
        try appendOneTurn(parent, turn: 0)
        try store.create("taken")

        #expect(throws: SessionForkError.self) {
            try store.fork(.log(parent), childSessionId: "taken")
        }
        #expect(throws: SessionForkError.self) {
            try store.fork(.log(parent), boundary: try SessionSeq(999))
        }
        #expect(throws: SessionForkError.self) {
            try store.fork(.id("找不到"))
        }
        // 同 id 的独立实例不是活实例。
        let impostor = try SessionLog(id: "parent")
        #expect(throws: SessionForkError.self) {
            try store.fork(.log(impostor))
        }
    }

    @Test("源日志开着尾轮时,子种子的收尾原因是 forked")
    func forkClosesOpenTailWithForkedReason() throws {
        let store = SessionStore()
        let parent = try store.create("parent")
        try appendTurnStart(parent, turn: 0)
        try appendStepStart(parent, turn: 0, step: 0)
        try appendUser(parent, text: "没答完")
        let child = try store.fork(.log(parent), childSessionId: "child")
        let childEvents = child.snapshotEvents()
        // 前缀 3 条 + 标记 + user/result?没有工具调用,只有 step/end 与 turn/end。
        #expect(childEvents.count == 6)
        #expect(childEvents[4].data == .stepEnd(StepEndData(turn: 0, step: 0)))
        #expect(childEvents[5].data == .turnEnd(TurnEndData(turn: 0, reason: .forked)))
        // 派生历史可读:用户消息还在。
        let messages = try child.deriveMessages()
        #expect(messages.contains { $0.role == "user" })
    }
}

@Suite("登记处", .timeLimit(.minutes(5)))
struct SessionStoreTests {
    struct Boom: Error {}

    @Test("create/get/list;同 id 冲突;省略 id 由 store 现造")
    func createGetList() throws {
        let store = SessionStore()
        let a = try store.create("a")
        let b = try store.create()
        #expect(store.get("a") === a)
        #expect(b.id.hasPrefix("session-"))
        #expect(store.list().map(\.id) == ["a", b.id])
        #expect(throws: SessionError.self) {
            try store.create("a")
        }
    }

    @Test("观察者按注册先后同步通知,append 返回前通知完;注销即时生效")
    func observersNotifiedInOrderBeforeReturn() throws {
        let store = SessionStore()
        let session = try store.create("s")
        let trail = Trail()
        let first = session.addEventObserver { _, event in
            trail.note("甲:\(event.type)")
        }
        let second = session.addEventObserver { _, event in
            trail.note("乙:\(event.type)")
        }
        try appendUser(session, text: "一条")
        // 返回时两个观察者都已折完。
        #expect(trail.all == ["甲:user/message", "乙:user/message"])
        first.cancel()
        try appendUser(session, text: "又一条")
        #expect(trail.all == ["甲:user/message", "乙:user/message", "乙:user/message"])
        _ = second
    }

    @Test("发布期重入 append 被拒:回调里读可以重入,追加不行")
    func reentrantAppendRejected() throws {
        let store = SessionStore()
        let session = try store.create("s")
        let trail = Trail()
        _ = session.addEventObserver { log, _ in
            do {
                try log.append(.turnStart(TurnStartData(turn: 9)))
                trail.note("重入居然成功")
            } catch {
                trail.note("重入被拒")
            }
        }
        try appendUser(session, text: "一条")
        #expect(trail.all == ["重入被拒"])
    }

    @Test("创建处理器抛错否决创建并回滚:条目删除、会话永久只读")
    func creationVetoRollsBack() throws {
        let store = SessionStore()
        let holder = SlotBox()
        _ = store.addCreationHandler { session in
            holder.session = session
            if session.id == "veto" {
                throw Boom()
            }
        }
        #expect(throws: Boom.self) {
            try store.create("veto")
        }
        #expect(store.get("veto") == nil)
        // 回滚后的会话实例不再接受写入。
        if let vetoed = holder.session {
            #expect(throws: SessionError.self) {
                try appendTurnStart(vetoed, turn: 0)
            }
        }
        // 其他会话照常创建。
        let ok = try store.create("ok")
        try appendTurnStart(ok, turn: 0)
    }

    @Test("remove 之后:会话永久只读、disposed 播报恰好一次;未播报完成的条目只删不发")
    func removeDetachesSession() throws {
        let store = SessionStore()
        let disposed = Trail()
        _ = store.addDisposalHandler { session in
            disposed.note(session.id)
        }
        let session = try store.create("r")
        try appendTurnStart(session, turn: 0)
        store.remove("r")
        #expect(store.get("r") == nil)
        #expect(disposed.all == ["r"])
        #expect(throws: SessionError.self) {
            try appendTurnStart(session, turn: 1)
        }
        // 再 remove 是无操作,不重复播报。
        store.remove("r")
        #expect(disposed.all == ["r"])
    }

    @Test("flush 转调持久化处理器:无处理器返回 false;并行叫起、失败在全部结算后抛出")
    func flushDelegates() async throws {
        let store = SessionStore()
        let log = try store.create("f")
        try appendTurnStart(log, turn: 0)
        #expect(try await store.flush(log) == false)

        let trail = Trail()
        _ = store.addFlushHandler { session in
            trail.note("A:\(session.id)")
        }
        #expect(try await store.flush(log) == true)
        #expect(trail.all == ["A:f"])

        _ = store.addFlushHandler { _ in
            throw Boom()
        }
        _ = store.addFlushHandler { session in
            trail.note("C:\(session.id)")
        }
        await #expect(throws: Boom.self) {
            try await store.flush(log)
        }
        // 失败不阻止其他处理器(DSH allSettled)。
        #expect(trail.all == ["A:f", "A:f", "C:f"])
    }

    @Test("flush 只对活着的日志可用")
    func flushRequiresLiveSession() async throws {
        let store = SessionStore()
        let detached = try SessionLog(id: "ghost")
        await #expect(throws: SessionError.self) {
            try await store.flush(detached)
        }
    }

    @Test("消息投影:登记后事件改写已有消息;注销后缓存拒绝再读;同类型重复登记被拒")
    func messageProjectionLifecycle() throws {
        final class EchoProjection: SessionMessageProjection {
            let type = "vela/test/projection"
            // DSH 的读法(compaction-image-offload/src/projection.ts):原始消息从事件窗口按
            // 序号取(context.events[seq - baseSeq]),context.messages 只有之前投影过的。
            func project(_ event: SessionEvent, context: SessionMessageProjectionContext) throws -> [SessionSeq: SessionMessage] {
                guard case .plugin(let record) = event.data,
                      case .number(let target)? = record.data["target"] else { return [:] }
                let seq = SessionSeq(unvalidated: Int(target))
                let index = seq.value - context.baseSeq.value
                guard index >= 0 && index < context.events.count,
                      case .userMessage(var message) = context.events[index].data else { return [:] }
                message.content = [ContentBlock.text(TextBlock(text: "改写"))]
                return [seq: .user(message)]
            }
        }

        let store = SessionStore()
        let registration = try store.registerMessageProjection(EchoProjection())
        #expect(throws: SessionError.self) {
            try store.registerMessageProjection(EchoProjection())
        }
        let session = try store.create("proj")
        try appendTurnStart(session, turn: 0)
        let user = try appendUser(session, text: "原文")
        try session.append(.plugin(PluginRecord(
            type: "vela/test/projection",
            data: .object(["target": .number(Double(user.seq.value))]))))
        // 派生历史里那条用户消息被改写;消息身份保留。
        let messages = try session.deriveMessages()
        #expect(messages.contains { message in
            message.id == "u1" && message.content == [ContentBlock.text(TextBlock(text: "改写"))]
        })
        // contentGeneration 因消息改动而推进。
        #expect(try session.surface().contentGeneration == 1)
        // 注销定义后,缓存的消息不能脱离定义再读。
        registration.cancel()
        #expect(throws: SessionError.self) {
            try session.deriveMessages()
        }
        #expect(throws: SessionError.self) {
            try session.surface()
        }
    }
}

/// 测试里存一个会话引用的小盒子。
final class SlotBox: @unchecked Sendable {
    var session: SessionLog?
}

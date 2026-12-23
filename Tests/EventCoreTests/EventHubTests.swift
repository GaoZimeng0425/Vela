import Foundation
import GRDB
import Testing
@testable import EventCore

/// EventHub(ADR-0023 第 3–6 条、第 10 节):查表投递、产出句柄、取件循环、重放、故障。
@Suite("EventHub", .timeLimit(.minutes(1)))
struct EventHubTests {
    private func table(_ routes: [Route], nodes: [String: NodeDeclaration] = [:]) -> RouteTable {
        RouteTable(nodes: nodes, routes: routes)
    }

    private func targets(_ store: EventStore, seq: Int, among nodes: [String]) throws -> [String] {
        try nodes.filter { try store.deliveries(for: $0).contains { $0.seq == seq } }
    }

    // MARK: - 投递语义

    @Test("分叉:一条事件命中几条路由投几个节点")
    func fanOut() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "a"), Route(from: "test.tick", to: "b")]))
        let e = try #require(await hub.receive(sourceEvent("x"), from: "timer"))
        #expect(try targets(store, seq: e.seq, among: ["a", "b"]) == ["a", "b"])
    }

    @Test("通配跨段:task.* 命中 task.desktop.notice,不命中 task 本身")
    func wildcardAcrossSegments() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "task.*", to: "board")]))
        let deep = try #require(await hub.receive(sourceEvent("1", "task.desktop.notice"), from: "main"))
        let bare = try #require(await hub.receive(sourceEvent("2", "task"), from: "main"))
        #expect(try store.deliveries(for: "board").map(\.seq) == [deep.seq])
        #expect(bare.seq == 2)
    }

    @Test("同一节点被多条路由命中只投一次;精确与通配同时命中到不同节点都投")
    func dedupPerNodeAndExactPlusWildcard() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([
            Route(from: "task.completed", to: "main"),
            Route(from: "task.*", to: "main"),
            Route(from: "task.*", to: "board"),
        ]))
        let e = try #require(await hub.receive(sourceEvent("1", "task.completed"), from: "desktop"))
        #expect(try store.deliveries(for: "main").map(\.seq) == [e.seq])
        #expect(try store.deliveries(for: "board").map(\.seq) == [e.seq])
    }

    @Test("source 过滤:写了 source 的路由只认那个来源")
    func sourceFilter() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "a", source: "timer")]))
        await hub.receive(sourceEvent("1"), from: "timer")
        await hub.receive(sourceEvent("2"), from: "other")
        #expect(try store.deliveries(for: "a").map(\.seq) == [1])
    }

    @Test("无人接:只记录,没有投递记录")
    func unclaimedOnlyRecorded() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "other", to: "a")]))
        let e = try #require(await hub.receive(sourceEvent("1"), from: "timer"))
        #expect(try store.events(in: 1...1).events == [e])
        #expect(try store.deliveries(for: "a").isEmpty)
    }

    @Test("去重:同 (来源, id) 只收一次,盖章 hops 0、rootSeq = 自己")
    func dedupAndStamp() async throws {
        let hub = EventHub(store: .inMemory())
        let first = try #require(await hub.receive(sourceEvent("a"), from: "timer"))
        #expect(await hub.receive(sourceEvent("a"), from: "timer") == nil)
        let second = try #require(await hub.receive(sourceEvent("b"), from: "timer"))
        #expect(first.hops == 0 && first.rootSeq == first.seq && first.source == "timer")
        #expect(second.seq == 2 && second.rootSeq == 2)
    }

    @Test("组装根接在某条后面补一条:根序号继承、深度 +1、来源仍是交来的那个;同 (来源, id) 照旧只收一次,声明外照旧拒收")
    func receiveAfterParent() async throws {
        let hub = EventHub(store: .inMemory(), routes: table([], nodes: ["app": NodeDeclaration(produces: ["task.failed"])]))
        let root = try #require(await hub.receive(sourceEvent("k"), from: "timer"))
        let step = try #require(await hub.receive(sourceEvent("d", "task.desktop"), from: "main", after: root))
        await hub.receive(sourceEvent("other"), from: "timer")
        let late = try #require(await hub.receive(sourceEvent("f", "task.failed"), from: "app", after: step))
        #expect(late.seq == 4 && late.rootSeq == 1 && late.hops == 2 && late.source == "app")
        #expect(await hub.submit(sourceEvent("f", "task.failed"), from: "app", after: root) == .duplicate)
        #expect(await hub.submit(sourceEvent("g", "task.completed"), from: "app", after: step) == .refused)
    }

    @Test("声明过的入口交来声明外的类型:拒收并警告")
    func declaredSourceMustProduce() async throws {
        let sink = ProblemSink()
        let hub = EventHub(store: .inMemory(),
                           routes: table([], nodes: ["keyboard": NodeDeclaration(produces: ["input.typed"])]),
                           onProblem: sink.handler)
        #expect(await hub.receive(sourceEvent("1", "input.typed"), from: "keyboard") != nil)
        #expect(await hub.receive(sourceEvent("2", "task.desktop"), from: "keyboard") == nil)
        #expect(sink.warnings.count == 1)
        #expect(sink.warnings.first?.message.contains("task.desktop") == true)
    }

    // MARK: - 产出句柄

    @Test("产出句柄:hops +1、rootSeq 继承、来源 = 节点;20 层深照常投递")
    func emitChainDeep() async throws {
        let store = EventStore.inMemory()
        let routes = table([Route(from: "chain.*", to: "relay")],
                           nodes: ["relay": NodeDeclaration(consumes: ["chain.*"], produces: ["chain.*"])])
        let hub = EventHub(store: store, routes: routes)
        let relay = RecordingNode("relay") { event, emit in
            guard event.hops < 20 else { return }
            await emit.emit(SourceEvent(id: "step-\(event.hops + 1)", type: "chain.step"))
        }
        await hub.connect(relay)
        let root = try #require(await hub.receive(sourceEvent("start", "chain.start"), from: "timer"))
        await until { relay.handled.count == 21 }
        let chain = try store.events(rootSeq: root.seq).events
        #expect(chain.map(\.hops) == Array(0...20))
        #expect(chain.allSatisfy { $0.rootSeq == root.seq })
        #expect(chain.dropFirst().allSatisfy { $0.source == "relay" })
        await until(store) { (try? store.deliveries(for: "relay", states: [.taken]).count) == 21 }
    }

    @Test("产出句柄:声明外的类型、未声明的节点都不收,各记一条警告")
    func emitOutsideDeclarationRejected() async throws {
        let store = EventStore.inMemory()
        let sink = ProblemSink()
        let routes = table([Route(from: "test.tick", to: "a"), Route(from: "test.tick", to: "ghost")],
                           nodes: ["a": NodeDeclaration(consumes: ["test.tick"], produces: ["a.done"])])
        let hub = EventHub(store: store, routes: routes, onProblem: sink.handler)
        let a = RecordingNode("a") { _, emit in
            await emit.emit(SourceEvent(id: "ok", type: "a.done"))
            await emit.emit(SourceEvent(id: "bad", type: "b.done"))
        }
        let ghost = RecordingNode("ghost") { _, emit in await emit.emit(SourceEvent(id: "g", type: "a.done")) }
        await hub.connect(a)
        await hub.connect(ghost)
        await hub.receive(sourceEvent("1"), from: "timer")
        await until { sink.warnings.count == 2 }
        #expect(try store.events(ofType: "a.done").events.map(\.id) == ["ok"])
        #expect(try store.events(ofType: "b.done").events.isEmpty)
    }

    // MARK: - 取件循环

    @Test("handle 抛错:记出错带原因并警告,后面照取")
    func handleFailureSkips() async throws {
        let store = EventStore.inMemory()
        let sink = ProblemSink()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]), onProblem: sink.handler)
        for id in ["1", "2", "3"] { await hub.receive(sourceEvent(id), from: "timer") }
        let node = RecordingNode("n") { event, _ in
            if event.id == "2" { throw TestFailure(description: "不认这条") }
        }
        await hub.connect(node)
        await until(store) { (try? store.deliveries(for: "n", states: [.pending]).isEmpty) == true }
        let all = try store.deliveries(for: "n")
        #expect(all.map(\.state) == [.taken, .failed, .taken])
        if all.count > 1 { #expect(all[1].reason == "不认这条") } // 上面那条到点返回后可能不足两条:别再越界崩掉
        #expect(sink.warnings.count == 1)
        #expect(try store.cursor(for: "n") == 3)
    }

    @Test("resume 只取待取;replay(from: 0) 先重交全部(含已取)再接着取")
    func resumeVersusReplay() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]))
        for id in ["1", "2", "3"] { await hub.receive(sourceEvent(id), from: "timer") }
        try store.markTaken(node: "n", seq: 1)
        try store.markFailed(node: "n", seq: 2, reason: "x")

        let resumed = RecordingNode("n")
        await hub.connect(resumed)
        await until { resumed.handled.count == 1 }
        #expect(resumed.handled.map(\.seq) == [3])
        await hub.disconnect("n")

        let replayed = RecordingNode("n")
        await hub.connect(replayed, start: .replay(from: 0))
        await hub.receive(sourceEvent("4"), from: "timer")
        await until(store) { replayed.handled.count == 4 && (try? store.deliveries(for: "n", states: [.pending]).isEmpty) == true }
        #expect(replayed.handled.map(\.seq) == [1, 2, 3, 4])
        // 重放不改写历史:原来出错的那条仍是出错、原因还在
        let history = try store.deliveries(for: "n")
        #expect(history.map(\.state) == [.taken, .failed, .taken, .taken])
        if history.count > 1 { #expect(history[1].reason == "x") } // 同上:不足两条时不越界
    }

    @Test("叫醒信号丢了也不丢事件:接上时把上次留下的待取一并取完")
    func connectDrainsBacklog() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]))
        for i in 1...150 { await hub.receive(sourceEvent("e\(i)"), from: "timer") } // 多于一批
        let node = RecordingNode("n")
        await hub.connect(node)
        await until { node.handled.count == 150 }
        #expect(node.handled.map(\.seq) == Array(1...150))
    }

    @Test("一个节点一直不取:别的节点照常收到,它的待取超过 64 条也一条不丢")
    func stuckNodeLosesNothing() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "fast"), Route(from: "test.tick", to: "stuck")]))
        let exited = Gate()
        let stuck = RecordingNode("stuck") { _, _ in
            defer { Task { await exited.open() } }
            try await Task.sleep(for: .seconds(3600))
        }
        let fast = RecordingNode("fast")
        await hub.connect(stuck)
        await hub.connect(fast)
        for i in 1...100 { await hub.receive(sourceEvent("e\(i)"), from: "timer") }
        await until { fast.handled.count == 100 }
        #expect(stuck.handled.count == 1)
        let pending = try store.deliveries(for: "stuck", states: [.pending])
        #expect(pending.map(\.seq) == Array(1...100))
        await hub.disconnect("stuck")
        await until { await exited.isOpen } // 被取消的 handle 已退出
        #expect(try store.deliveries(for: "stuck", states: [.pending]).count == 100) // 断开取消的那条仍待取
    }

    @Test("进程在任意位置被杀:重开同一库,已提交一条不少、待取与之前一致、去重与序号跨重启")
    func killAndRestart() async throws {
        let url = tempURL()
        let firstStore = try EventStore(url: url)
        let first = EventHub(store: firstStore, routes: table([Route(from: "test.tick", to: "n")]))
        let node = RecordingNode("n") { event, _ in
            if event.seq >= 4 { try await Task.sleep(for: .seconds(3600)) } // 第 4 条处理中被「杀」
        }
        await first.connect(node)
        for i in 1...6 { await first.receive(sourceEvent("e\(i)"), from: "timer") }
        await until { node.handled.count == 4 }
        let before = try firstStore.deliveries(for: "n", states: [.pending]).map(\.seq)
        #expect(before == [4, 5, 6])

        // 不收尾,直接重开同一份库
        let reopened = try EventStore(url: url)
        let second = EventHub(store: reopened, routes: table([Route(from: "test.tick", to: "n")]))
        #expect(reopened.startupBoundary == 6)
        #expect(try reopened.events(in: 1...6).events.map(\.id) == (1...6).map { "e\($0)" })
        #expect(try reopened.deliveries(for: "n", states: [.pending]).map(\.seq) == before)
        let revived = RecordingNode("n")
        await second.connect(revived)
        await until { revived.handled.count == 3 }
        #expect(revived.handled.map(\.seq) == [4, 5, 6])
        #expect(await second.receive(sourceEvent("e2"), from: "timer") == nil)
        #expect(await second.receive(sourceEvent("e7"), from: "timer")?.seq == 7)
        await first.disconnect("n")
    }

    @Test("写盘失败(事件写了、投递没写 → 整个事务回滚):不派发、不占序号、回调报错,修好后重发拿到原序号")
    func writeFailureReported() async throws {
        let url = tempURL()
        let store = try EventStore(url: url)
        let sink = ProblemSink()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]), onProblem: sink.handler)
        #expect(await hub.receive(sourceEvent("e1"), from: "timer")?.seq == 1)

        let raw = try DatabaseQueue(path: url.path)
        try await raw.write {
            try $0.execute(sql: "CREATE TRIGGER fail_delivery BEFORE INSERT ON delivery BEGIN SELECT RAISE(ABORT, 'injected'); END")
        }
        #expect(await hub.receive(sourceEvent("e2"), from: "timer") == nil)
        #expect(sink.errors.count == 1)
        #expect(sink.errors.first?.area == .storage)
        #expect(sink.errors.first?.message.contains("id e2") == true)
        #expect(try store.events(in: 1...10).events.map(\.id) == ["e1"]) // event 表里没有 e2
        #expect(try store.deliveries(for: "n").map(\.seq) == [1])

        try await raw.write { try $0.execute(sql: "DROP TRIGGER fail_delivery") }
        #expect(await hub.receive(sourceEvent("e2"), from: "timer")?.seq == 2) // 重发:序号没被占
    }

    @Test("submit 分三种:写进(带盖章事件)、重复、拒收(信任边界、声明外、写不进、库打不开)")
    func submitOutcomes() async throws {
        let url = tempURL()
        let store = try EventStore(url: url)
        let nodes = ["timer": NodeDeclaration(produces: ["test.*"])]
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")], nodes: nodes))
        let first = await hub.submit(sourceEvent("e1"), from: "timer")
        #expect(first.recorded?.seq == 1 && first.recorded?.source == "timer")
        // 重复:同来源同 id
        #expect(await hub.submit(sourceEvent("e1"), from: "timer") == .duplicate)
        // 信任边界:input.* 不是 voice/keyboard 交来的
        #expect(await hub.submit(sourceEvent("i1", "input.typed"), from: "timer") == .refused)
        // 声明外:timer 声明只产出 test.*
        #expect(await hub.submit(sourceEvent("o1", "other.tick"), from: "timer") == .refused)
        // 写不进:投递表插不进,整个事务回滚
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write {
            try $0.execute(sql: "CREATE TRIGGER fail_delivery BEFORE INSERT ON delivery BEGIN SELECT RAISE(ABORT, 'injected'); END")
        }
        #expect(await hub.submit(sourceEvent("e2"), from: "timer") == .refused)
        try await raw.write { try $0.execute(sql: "DROP TRIGGER fail_delivery") }
        #expect(await hub.submit(sourceEvent("e2"), from: "timer").recorded?.seq == 2)
        // 日志库打不开
        #expect(await EventHub(unavailable: "坏了").submit(sourceEvent("x"), from: "timer") == .refused)
        // receive 是薄包装:重复返回 nil
        #expect(await hub.receive(sourceEvent("e1"), from: "timer") == nil)
    }

    @Test("产出句柄的 submit 分三种:写进(深度 +1、根序号继承)、重复、声明外拒收")
    func handleSubmitOutcomes() async throws {
        let nodes = ["timer": NodeDeclaration(produces: ["test.*"]), "n": NodeDeclaration(produces: ["out.*"])]
        let hub = EventHub(store: EventStore.inMemory(), routes: table([Route(from: "test.tick", to: "n")], nodes: nodes))
        let parent = try #require(await hub.submit(sourceEvent("e1"), from: "timer").recorded)
        let handle = EmitHandle(nodeID: "n", event: parent, hub: hub)
        let first = await handle.submit(sourceEvent("o1", "out.done"))
        #expect(first.recorded?.hops == parent.hops + 1 && first.recorded?.rootSeq == parent.rootSeq && first.recorded?.source == "n")
        #expect(await handle.submit(sourceEvent("o1", "out.done")) == .duplicate)
        #expect(await handle.submit(sourceEvent("o2", "test.tick")) == .refused) // n 没声明产出 test.*
        #expect(await handle.emit(sourceEvent("o1", "out.done")) == nil) // emit 是薄包装
    }

    @Test("日志库打不开:所有事件拒收并报错,节点接不上")
    func unavailableStoreRejectsEverything() async throws {
        let sink = ProblemSink()
        let hub = EventHub(unavailable: "磁盘满", routes: table([Route(from: "test.tick", to: "n")]), onProblem: sink.handler)
        let node = RecordingNode("n")
        await hub.connect(node)
        #expect(await hub.receive(sourceEvent("e1"), from: "timer") == nil)
        #expect(await hub.connectedNodes.isEmpty)
        #expect(sink.errors.count == 2)
        #expect(sink.errors.allSatisfy { $0.area == .storage && $0.message.contains("事件日志打不开") })
        #expect(node.handled.isEmpty)
    }

    // MARK: - 信任边界

    @Test("信任边界:未声明的来源交 input.typed 被拒——报错、不写库、无投递、不占序号")
    func untrustedInputFromUndeclaredSource() async throws {
        let store = EventStore.inMemory()
        let sink = ProblemSink()
        let hub = EventHub(store: store, routes: table([Route(from: "input.*", to: "main")]), onProblem: sink.handler)
        #expect(await hub.receive(sourceEvent("1", "input.typed"), from: "webhook") == nil)
        #expect(sink.errors.count == 1 && sink.errors.first?.area == .intake)
        #expect(try store.events(in: 0...100).events.isEmpty)
        #expect(try store.deliveries(for: "main").isEmpty)
        #expect(await hub.receive(sourceEvent("2", "input.typed"), from: "keyboard")?.seq == 1)
    }

    @Test("信任边界:声明了、也声明产出 input.* 但不是 voice/keyboard 的入口同样被拒")
    func untrustedInputFromDeclaredSource() async throws {
        let store = EventStore.inMemory()
        let sink = ProblemSink()
        let routes = table([Route(from: "input.*", to: "main")],
                           nodes: ["rogue": NodeDeclaration(produces: ["input.*"]), "voice": NodeDeclaration(produces: ["input.utterance"])])
        let hub = EventHub(store: store, routes: routes, onProblem: sink.handler)
        #expect(await hub.receive(sourceEvent("1", "input.typed"), from: "rogue") == nil)
        #expect(sink.errors.count == 1)
        #expect(try store.events(in: 0...100).events.isEmpty)
        #expect(await hub.receive(sourceEvent("2", "input.utterance"), from: "voice")?.seq == 1)
    }

    @Test("信任边界:节点经产出句柄交 input.* 被拒(即使声明了),报错不写库")
    func untrustedInputViaEmit() async throws {
        let store = EventStore.inMemory()
        let sink = ProblemSink()
        let routes = table([Route(from: "test.tick", to: "agent")],
                           nodes: ["agent": NodeDeclaration(consumes: ["test.tick"], produces: ["input.typed"])])
        let hub = EventHub(store: store, routes: routes, onProblem: sink.handler)
        let agent = RecordingNode("agent") { _, emit in await emit.emit(SourceEvent(id: "fake", type: "input.typed")) }
        await hub.connect(agent)
        await hub.receive(sourceEvent("1"), from: "timer")
        await until { sink.errors.count == 1 }
        #expect(sink.errors.first?.area == .intake)
        #expect(try store.events(ofType: "input.*").events.isEmpty)
    }

    @Test("同 id 重连:旧循环交完手上那条就停,同批后面的由新节点处理")
    func reconnectStopsOldBatch() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]))
        for id in ["e1", "e2", "e3"] { await hub.receive(sourceEvent(id), from: "timer") } // 同一批
        let gate = Gate()
        let first = RecordingNode("n") { _, _ in await gate.waitIgnoringCancellation() }
        await hub.connect(first)
        await until { first.handled.count == 1 }

        let second = RecordingNode("n")
        await hub.connect(second) // 旧的卡在 e1 上,不理会取消
        await gate.open()
        await until(store) { (try? store.deliveries(for: "n", states: [.pending]).isEmpty) == true }
        #expect(first.handled.map(\.seq) == [1])
        #expect(second.handled.map(\.seq) == [2, 3])
    }

    @Test("同 id 重连:新循环等旧的那条交完才开始,并发处理数始终 ≤ 1,同一事件不交两次")
    func reconnectWaitsForPrevious() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]))
        let gate = Gate()
        let meter = ConcurrencyMeter()
        let behavior: RecordingNode.Behavior = { _, _ in
            meter.enter()
            defer { meter.leave() }
            await gate.waitIgnoringCancellation() // 卡在 handle 里,不理会取消
        }
        let first = RecordingNode("n", behavior: behavior)
        await hub.connect(first)
        await hub.receive(sourceEvent("e1"), from: "timer")
        await until { first.handled.count == 1 }

        let second = RecordingNode("n", behavior: behavior)
        await hub.connect(second) // 旧的还卡在 e1 上
        await hub.receive(sourceEvent("e2"), from: "timer")
        await gate.open()
        await until(store) { (try? store.deliveries(for: "n", states: [.pending]).isEmpty) == true }
        #expect(meter.peak == 1)
        #expect((first.handled + second.handled).map(\.seq) == [1, 2])
        #expect(second.handled.map(\.seq) == [2])
    }

    @Test("事件编码失败(body 含 NaN):报错、不占序号")
    func encodingFailureReported() async throws {
        let sink = ProblemSink()
        let hub = EventHub(store: .inMemory(), onProblem: sink.handler)
        #expect(await hub.receive(sourceEvent("nan", body: .number(.nan)), from: "timer") == nil)
        #expect(sink.errors.count == 1)
        #expect(await hub.receive(sourceEvent("ok"), from: "timer")?.seq == 1)
    }

    @Test("投递读不出的事件:带序号报错、记出错,后面照取")
    func unreadableDeliverySkipped() async throws {
        let url = tempURL()
        let store = try EventStore(url: url)
        let sink = ProblemSink()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]), onProblem: sink.handler)
        for id in ["1", "2", "3"] { await hub.receive(sourceEvent(id), from: "timer") }
        try await store.db.write { try $0.execute(sql: "UPDATE event SET body = '{' WHERE seq = 2") }
        let node = RecordingNode("n")
        await hub.connect(node)
        await until { node.handled.count == 2 }
        #expect(node.handled.map(\.seq) == [1, 3])
        await until(store) { (try? store.deliveries(for: "n").map(\.state)) == [.taken, .failed, .taken] }
        #expect(sink.errors.contains { $0.message.contains("第 2 条") })
    }
}

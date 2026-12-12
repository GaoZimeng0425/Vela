import Foundation
import Testing
@testable import EventCore

/// EventHub(ADR-0023 第 3–6 条、第 10 节):查表投递、产出句柄、取件循环、重放、故障。
@Suite("EventHub")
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
        #expect(await eventually { relay.handled.count == 21 })
        let chain = try store.events(rootSeq: root.seq).events
        #expect(chain.map(\.hops) == Array(0...20))
        #expect(chain.allSatisfy { $0.rootSeq == root.seq })
        #expect(chain.dropFirst().allSatisfy { $0.source == "relay" })
        #expect(await eventually { (try? store.deliveries(for: "relay", states: [.taken]).count) == 21 })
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
        #expect(await eventually { sink.warnings.count == 2 })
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
        #expect(await eventually { (try? store.deliveries(for: "n", states: [.pending]).isEmpty) == true })
        let all = try store.deliveries(for: "n")
        #expect(all.map(\.state) == [.taken, .failed, .taken])
        #expect(all[1].reason == "不认这条")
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
        #expect(await eventually { resumed.handled.count == 1 })
        #expect(resumed.handled.map(\.seq) == [3])
        await hub.disconnect("n")

        let replayed = RecordingNode("n")
        await hub.connect(replayed, start: .replay(from: 0))
        await hub.receive(sourceEvent("4"), from: "timer")
        #expect(await eventually { replayed.handled.count == 4 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(replayed.handled.map(\.seq) == [1, 2, 3, 4])
    }

    @Test("叫醒信号丢了也不丢事件:接上时把上次留下的待取一并取完")
    func connectDrainsBacklog() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "n")]))
        for i in 1...150 { await hub.receive(sourceEvent("e\(i)"), from: "timer") }  // 多于一批
        let node = RecordingNode("n")
        await hub.connect(node)
        #expect(await eventually { node.handled.count == 150 })
        #expect(node.handled.map(\.seq) == Array(1...150))
    }

    @Test("一个节点一直不取:别的节点照常收到,它的待取超过 64 条也一条不丢")
    func stuckNodeLosesNothing() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: table([Route(from: "test.tick", to: "fast"), Route(from: "test.tick", to: "stuck")]))
        let stuck = RecordingNode("stuck") { _, _ in try await Task.sleep(for: .seconds(3600)) }
        let fast = RecordingNode("fast")
        await hub.connect(stuck)
        await hub.connect(fast)
        for i in 1...100 { await hub.receive(sourceEvent("e\(i)"), from: "timer") }
        #expect(await eventually { fast.handled.count == 100 })
        #expect(stuck.handled.count == 1)
        let pending = try store.deliveries(for: "stuck", states: [.pending])
        #expect(pending.map(\.seq) == Array(1...100))
        await hub.disconnect("stuck")
        try await Task.sleep(for: .milliseconds(50))
        #expect(try store.deliveries(for: "stuck", states: [.pending]).count == 100)  // 断开取消的那条仍待取
    }

    @Test("进程在任意位置被杀:重开同一库,已提交一条不少、待取与之前一致、去重与序号跨重启")
    func killAndRestart() async throws {
        let url = tempURL()
        let firstStore = try EventStore(url: url)
        let first = EventHub(store: firstStore, routes: table([Route(from: "test.tick", to: "n")]))
        let node = RecordingNode("n") { event, _ in
            if event.seq >= 4 { try await Task.sleep(for: .seconds(3600)) }  // 第 4 条处理中被「杀」
        }
        await first.connect(node)
        for i in 1...6 { await first.receive(sourceEvent("e\(i)"), from: "timer") }
        #expect(await eventually { node.handled.count == 4 })
        let before = try firstStore.deliveries(for: "n", states: [.pending]).map(\.seq)
        #expect(before == [4, 5, 6])

        // 不收尾,直接重开同一份库
        let reopened = try EventStore(url: url)
        let second = EventHub(store: reopened, routes: table([Route(from: "test.tick", to: "n")]))
        #expect(reopened.startupBoundary == 6)
        #expect(try reopened.events(in: 1...6).events.map(\.id) == (1...6).map { "e\($0)" })
        #expect(try reopened.deliveries(for: "n", states: [.pending]).map(\.seq) == before)
        #expect(await second.receive(sourceEvent("e2"), from: "timer") == nil)
        #expect(await second.receive(sourceEvent("e7"), from: "timer")?.seq == 7)
        await first.disconnect("n")
    }

    @Test("写盘失败(只读库):不派发、不占序号、问题回调收到错误,来源可重发")
    func writeFailureReported() async throws {
        let url = tempURL()
        let writable = EventHub(store: try EventStore(url: url), routes: table([Route(from: "test.tick", to: "n")]))
        #expect(await writable.receive(sourceEvent("e1"), from: "timer")?.seq == 1)

        let sink = ProblemSink()
        let broken = EventHub(store: try EventStore(url: url, readOnly: true),
                              routes: table([Route(from: "test.tick", to: "n")]), onProblem: sink.handler)
        let node = RecordingNode("n")
        await broken.connect(node)
        try await Task.sleep(for: .milliseconds(30))
        let handledBefore = node.handled.count
        #expect(await broken.receive(sourceEvent("e2"), from: "timer") == nil)
        // 只读库里节点取走 e1 后也记不了「已取」,那条另报一个错;这里只看 e2 的
        #expect(sink.errors.filter { $0.message.contains("id e2") }.count == 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(node.handled.count == handledBefore)  // 没写进的不派发

        #expect(await writable.receive(sourceEvent("e2"), from: "timer")?.seq == 2)  // 重发:序号没被占
        await broken.disconnect("n")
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
        #expect(await eventually { node.handled.count == 2 })
        #expect(node.handled.map(\.seq) == [1, 3])
        #expect(await eventually { (try? store.deliveries(for: "n").map(\.state)) == [.taken, .failed, .taken] })
        #expect(sink.errors.contains { $0.message.contains("第 2 条") })
    }
}

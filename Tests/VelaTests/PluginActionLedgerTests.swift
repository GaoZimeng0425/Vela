import Foundation
import Plugins
import Synchronization
import Testing
import TestTempRoot
import TestWaits
@testable import EventCore
@testable import Vela

/// 手拨的钟:`advance` 把到点的睡眠叫醒
private final class HandClock: PluginClock {
    private struct State {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var sleepers: [UUID: (Date, CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())

    func now() -> Date { state.withLock { $0.now } }

    func sleep(until deadline: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let due = state.withLock { state in
                    if deadline <= state.now || Task.isCancelled { return true }
                    state.sleepers[id] = (deadline, continuation)
                    return false
                }
                if due { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.1.resume()
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due = state.withLock { state in
            state.now += seconds
            let due = state.sleepers.filter { $0.value.0 <= state.now }
            due.keys.forEach { state.sleepers[$0] = nil }
            return due.values.map(\.1)
        }
        due.forEach { $0.resume() }
    }
}

private struct Desk {
    let store = EventStore.inMemory()
    let hub: EventHub
    let clock = HandClock()
    let ledger: PluginActionLedger
    let process = PluginProcessID(plugin: "slack", service: "s")

    init(reveal: @escaping @Sendable (Data) async -> Result<Data, PluginRevealFailure> = { .success($0) }) {
        hub = EventHub(store: store, routes: BuiltinRoutes.table)
        ledger = PluginActionLedger(.init(clock: clock, availability: { _ in .ready }, reveal: reveal))
    }

    /// 记下一件并让插件节点收下;返回动作号与当场的失败
    func send(_ action: String = "reply", answers: Bool = false, arguments: String = "{}",
              by caller: PluginCaller = .main) async throws -> (String, PluginActionFailure?) {
        let number = try await ledger.enter(process: process, action: action, answers: answers,
                                            arguments: Data(arguments.utf8), by: caller).get()
        let source = SourceEvent(id: "action:\(number)", type: "action.slack.\(action)", subject: number, summary: "slack",
                                 body: .object(["by": .string(caller.label)]))
        let event = try #require(await hub.submit(source, from: "main").recorded)
        let failure = await ledger.offer(number, handle: EmitHandle(nodeID: PluginRoutes.nodeID, event: event, hub: hub))
        return (number, failure)
    }

    func claim() async -> PluginJob? {
        await ledger.next(for: process, waiting: .milliseconds(1))
    }

    func outcomes() throws -> [SubscriberEvent] {
        try store.events(ofType: "outcome.*").events
    }

    func body(_ event: SubscriberEvent) -> [String: String] {
        MainAgentPort.fields(event.body)
    }

    /// 到时限的那一下是另一个任务做的,等它落库
    func settled(_ count: Int) async -> Bool {
        for _ in 0..<6000 {
            if (try? outcomes().count) == count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

@Suite("插件动作表", .timeLimit(.minutes(5)))
struct PluginActionLedgerTests {
    @Test("领一次、只给它一次;做成了记一条,告诉叫它的一方;重发认得出,别的进程不认")
    func claimAndReport() async throws {
        let desk = Desk()
        let (number, failure) = try await desk.send(arguments: #"{"text":"好"}"#)
        #expect(failure == nil && number.count == 12)
        let other = PluginProcessID(plugin: "slack", service: "other")
        #expect(await desk.ledger.report(number, from: desk.process, ok: true, content: "早了") == nil)
        let job = try #require(await desk.claim())
        #expect(job.number == number && job.name == "reply" && job.arguments == Data(#"{"text":"好"}"#.utf8))
        #expect(await desk.claim() == nil)
        #expect(await desk.ledger.report(number, from: other, ok: true, content: "冒领") == nil)
        #expect(await desk.ledger.report(number, from: desk.process, ok: true, content: "发好了")?.recorded != nil)
        #expect(await desk.ledger.report(number, from: desk.process, ok: true, content: "发好了") == .duplicate)
        let outcome = try #require(try desk.outcomes().first)
        #expect(outcome.type == "outcome.completed.slack.reply" && desk.body(outcome)["to"] == "main")
        let notes = await desk.ledger.takeCompleted(for: .main)
        #expect(notes.map(\.content) == ["发好了"])
        #expect(await desk.ledger.takeCompleted(for: .main).isEmpty)
        #expect(PluginOutcome.note(notes[0]).hasPrefix("〔插件结果〕slack 的 reply 做成了(动作 \(number))\n"))
    }

    @Test("要回话的记成 answered,不另留做成了那一行;没做成的带它说的话")
    func answeredAndRefused() async throws {
        let desk = Desk()
        let (asked, _) = try await desk.send("list", answers: true, by: .task("t-1"))
        _ = await desk.claim()
        _ = await desk.ledger.report(asked, from: desk.process, ok: true, content: "两个文件")
        let (refused, _) = try await desk.send()
        _ = await desk.claim()
        _ = await desk.ledger.report(refused, from: desk.process, ok: false, content: "频道不存在")
        let outcomes = try desk.outcomes()
        #expect(outcomes.map(\.type) == ["outcome.answered.slack.list", "outcome.failed.slack.reply"])
        #expect(desk.body(outcomes[0])["to"] == "t-1")
        #expect(desk.body(outcomes[1])["content"] == "频道不存在" && desk.body(outcomes[1])["sure"] == "true")
        #expect(await desk.ledger.takeCompleted(for: .task("t-1")).isEmpty)
    }

    @Test("同样的一件还没结果不再交;没领走的积到 20 件就不收了")
    func refusesDuplicatesAndFloods() async throws {
        let desk = Desk()
        let (number, _) = try await desk.send()
        let again = await desk.ledger.enter(process: desk.process, action: "reply", answers: false,
                                            arguments: Data("{}".utf8), by: .main)
        #expect(again == .failure(.duplicate(number: number)))
        for index in 1..<PluginActionLedger.queueLimit { _ = try await desk.send(arguments: #"{"n":\#(index)}"#) }
        let full = await desk.ledger.enter(process: desk.process, action: "reply", answers: false,
                                           arguments: Data(#"{"n":99}"#.utf8), by: .main)
        #expect(full == .failure(.tooMany))
    }

    @Test("插件没开、没接入当场说;手上正做着一件的算忙,照样排着")
    func offeredToUnavailablePlugin() async throws {
        let clock = HandClock()
        let state = Mutex(PluginAvailability.off)
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let ledger = PluginActionLedger(.init(clock: clock, availability: { _ in state.withLock { $0 } }))
        let process = PluginProcessID(plugin: "slack", service: "s")
        func offer(_ arguments: String) async throws -> PluginActionFailure? {
            let number = try await ledger.enter(process: process, action: "reply", answers: false,
                                                arguments: Data(arguments.utf8), by: .main).get()
            let source = SourceEvent(id: "action:\(number)", type: "action.slack.reply", subject: number, summary: "slack",
                                     body: .object([:]))
            let event = try #require(await hub.submit(source, from: "main").recorded)
            return await ledger.offer(number, handle: EmitHandle(nodeID: PluginRoutes.nodeID, event: event, hub: hub))
        }
        #expect(try await offer("1") == .notDone("插件「slack」没开,没有做。"))
        state.withLock { $0 = .notReady }
        #expect(try await offer("2") == .notDone("插件「slack」还没接入,没有做。"))
        state.withLock { $0 = .ready }
        #expect(try await offer("3") == nil)
        #expect(await ledger.next(for: process, waiting: .milliseconds(1)) != nil)
        state.withLock { $0 = .notReady }
        #expect(try await offer("4") == nil)
    }

    @Test("两分钟没人领算没做;领走十分钟没回音算不确定,真结果晚到了照收")
    func timeouts() async throws {
        let desk = Desk()
        let (unclaimed, _) = try await desk.send(arguments: "1")
        desk.clock.advance(PluginActionLedger.unclaimedLimit - 1)
        #expect(try desk.outcomes().isEmpty)
        desk.clock.advance(1)
        #expect(await desk.settled(1))
        #expect(await desk.claim() == nil)
        // 撤下了的再回话:只当重复,不另记
        #expect(await desk.ledger.report(unclaimed, from: desk.process, ok: true, content: "x") == .duplicate)
        #expect(try desk.outcomes().count == 1)
        let (claimed, _) = try await desk.send(arguments: "2")
        _ = await desk.claim()
        desk.clock.advance(PluginActionLedger.claimedLimit)
        #expect(await desk.settled(2))
        #expect(desk.body(try desk.outcomes()[1])["sure"] == "false")
        _ = await desk.ledger.report(claimed, from: desk.process, ok: true, content: "其实做了")
        #expect(try desk.outcomes().last?.id == "outcome:\(claimed):late")
        #expect(await desk.ledger.takeCompleted(for: .main).map(\.late) == [true])
    }

    @Test("进程停了:没领走的没做,领走没回的不确定;只是断开时手上有活的不撤")
    func lost() async throws {
        let desk = Desk()
        _ = try await desk.send(arguments: "1")
        _ = await desk.claim()
        _ = try await desk.send(arguments: "2")
        await desk.ledger.disconnected(desk.process)
        #expect(try desk.outcomes().isEmpty)
        await desk.ledger.lose(desk.process)
        let outcomes = try desk.outcomes()
        #expect(outcomes.map { desk.body($0)["sure"] } == ["false", "true"])
        _ = try await desk.send(arguments: "3")
        await desk.ledger.disconnected(desk.process)
        #expect(desk.body(try desk.outcomes()[2])["message"]?.contains("断开了,没有做") == true)
    }

    @Test("关插件:没领走的当场撤,领走的最多等一会儿")
    func drain() async throws {
        let desk = Desk()
        _ = try await desk.send(arguments: "1")
        _ = await desk.claim()
        _ = try await desk.send(arguments: "2")
        let started = ContinuousClock.now
        await desk.ledger.drain("slack", limit: .milliseconds(100))
        #expect(ContinuousClock.now - started >= .milliseconds(100))
        #expect(try desk.outcomes().count == 1)
    }

    @Test("挂着领的,新的一到就领走")
    func wakesWaiter() async throws {
        let desk = Desk()
        async let job = desk.ledger.next(for: desk.process, waiting: .seconds(10))
        try await Task.sleep(for: .milliseconds(20))
        let (number, _) = try await desk.send()
        #expect(await job?.number == number)
    }

    @Test("参数里的密钥换不出来:不交给它,说没做")
    func goneSecret() async throws {
        let desk = Desk(reveal: { _ in .failure(PluginRevealFailure(reason: "密钥不在了,没有做。")) })
        _ = try await desk.send()
        #expect(await desk.claim() == nil)
        #expect(desk.body(try desk.outcomes()[0])["message"] == "密钥不在了,没有做。")
    }

    @Test("重启后补:还没交给插件节点的说没做,交过的说不确定;干活 Agent 那件交给主 Agent;补一次就够")
    func recovery() async throws {
        let url = TestTempRoot.url.appendingPathComponent("plugin-recovery-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        func action(_ number: String) -> SourceEvent {
            SourceEvent(id: "action:\(number)", type: "action.slack.reply", subject: number, summary: "slack",
                        body: .object(["by": .string("t-1")]))
        }
        do {
            let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
            _ = await hub.submit(action("k1"), from: "main")
        }
        let store = try EventStore(url: url)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        await PluginActionRecovery.run(hub: hub)
        await PluginActionRecovery.run(hub: hub)
        let outcomes = try store.events(ofType: "outcome.*").events
        #expect(outcomes.count == 1)
        let body = MainAgentPort.fields(try #require(outcomes.first).body)
        #expect(body["to"] == "main" && body["sure"] == "true" && body["message"]?.contains("还没交给插件") == true)
    }
}

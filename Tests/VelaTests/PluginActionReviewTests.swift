import AgentCore
import Foundation
import Plugins
import Synchronization
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

private final class Noted<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

/// 不自己走的钟:只有 `advance` 能让到点的醒过来
private final class StoppedClock: PluginClock {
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

/// 头一个走到的停在这里,等 `open`;之后的直接过
private final class Gate: Sendable {
    private let arrived = AsyncStream.makeStream(of: Void.self)
    private let released = AsyncStream.makeStream(of: Void.self)
    private let armed = Mutex(true)

    func pass() async {
        let first = armed.withLock { armed in
            defer { armed = false }
            return armed
        }
        guard first else { return }
        arrived.continuation.yield()
        for await _ in released.stream { break }
    }

    func arrival() async {
        for await _ in arrived.stream { break }
    }

    func open() {
        released.continuation.yield()
    }
}

/// 内置路由表里拿掉插件节点的几样产出:交这类结果会被拒(当成没能记下)
private func routes(without types: [String]) -> RouteTable {
    let table = BuiltinRoutes.table
    var nodes = table.nodes
    let plugin = nodes[PluginRoutes.nodeID] ?? NodeDeclaration()
    nodes[PluginRoutes.nodeID] = NodeDeclaration(consumes: plugin.consumes,
                                                 produces: plugin.produces.filter { !types.contains($0) })
    return RouteTable(nodes: nodes, routes: table.routes)
}

private struct Bench {
    let store = EventStore.inMemory()
    let hub: EventHub
    let ledger: PluginActionLedger
    let process = PluginProcessID(plugin: "slack", service: "s")

    init(table: RouteTable = BuiltinRoutes.table, parts: PluginActionLedger.Parts = .init(availability: { _ in .ready })) {
        hub = EventHub(store: store, routes: table)
        ledger = PluginActionLedger(parts)
    }

    func send(_ arguments: String = "{}", answers: Bool = false, by caller: PluginCaller = .main, root: SubscriberEvent? = nil,
              process: PluginProcessID? = nil, watch: PluginCallerWatch = .init()) async throws -> String {
        let target = process ?? self.process
        let number = try await ledger.enter(process: target, action: "reply", answers: answers,
                                            arguments: Data(arguments.utf8), by: caller, watch: watch).get()
        let source = SourceEvent(id: "action:\(number)", type: "action.slack.reply", subject: number, summary: "slack",
                                 body: .object(["by": .string(caller.label)]))
        let sent: SubscriberEvent? = if let root {
            await EmitHandle(nodeID: "main", event: root, hub: hub).emit(source)
        } else {
            await hub.submit(source, from: "main").recorded
        }
        let event = try #require(sent)
        _ = await ledger.offer(number, handle: EmitHandle(nodeID: PluginRoutes.nodeID, event: event, hub: hub))
        return number
    }

    func claim() async -> PluginJob? {
        await ledger.next(for: process, waiting: .milliseconds(1))
    }

    func failures() throws -> [SubscriberEvent] {
        try store.events(ofType: "outcome.failed.*").events
    }
}

@Suite("插件动作表:评审补的", .timeLimit(.minutes(1)))
struct PluginActionReviewTests {
    /// 撤下两件的半路:第一件正在落库时让服务领走第二件,再放行。返回第二件回话时记成了什么
    private func claimDuring(_ withdraw: @escaping @Sendable (Bench, StoppedClock) async -> Void) async throws
        -> (Bench, String, IntakeOutcome?) {
        let gate = Gate()
        let clock = StoppedClock()
        let bench = Bench(parts: .init(clock: clock, availability: { _ in .ready },
                                       beforeRecordingFailure: { await gate.pass() }))
        _ = try await bench.send("1")
        let second = try await bench.send("2")
        let withdrawing = Task { await withdraw(bench, clock) }
        await gate.arrival()
        let job = await bench.claim()
        gate.open()
        await withdrawing.value
        #expect(job?.number == second)
        // 到时限那一串是钟叫起来的另一个任务,等它走完
        #expect(await TestWaits.until { (try? bench.failures().isEmpty) == false })
        try await Task.sleep(for: .milliseconds(50))
        return (bench, second, await bench.ledger.report(second, from: bench.process, ok: true, content: "做了"))
    }

    private func expectKeptClaimed(_ result: (Bench, String, IntakeOutcome?)) throws {
        let (bench, second, reported) = result
        #expect(reported?.recorded != nil)
        #expect(try !bench.failures().contains { $0.subject == second })
    }

    @Test("当口被领走:进程停了按领走算说不确定,真结果晚到照收")
    func claimedWhileLosing() async throws {
        let (bench, second, reported) = try await claimDuring { bench, _ in await bench.ledger.lose(bench.process) }
        #expect(reported?.recorded?.id == "outcome:\(second):late")
        let failed = try #require(try bench.failures().first { $0.subject == second })
        #expect(MainAgentPort.fields(failed.body)["sure"] == "false")
    }

    @Test("当口被领走:断开只撤还没领走的")
    func claimedWhileDisconnecting() async throws {
        try expectKeptClaimed(await claimDuring { bench, _ in await bench.ledger.disconnected(bench.process) })
    }

    @Test("当口被领走:关插件只撤还没领走的")
    func claimedWhileDraining() async throws {
        try expectKeptClaimed(await claimDuring { bench, _ in await bench.ledger.drain("slack", limit: .milliseconds(10)) })
    }

    @Test("当口被领走:没人领的时限不算到它头上")
    func claimedWhileExpiring() async throws {
        try expectKeptClaimed(await claimDuring { _, clock in clock.advance(PluginActionLedger.unclaimedLimit) })
    }

    @Test("要回话的按叫它的分开查重;会改东西的仍旧一起算")
    func duplicates() async throws {
        let bench = Bench()
        func enter(_ arguments: String, answers: Bool, by caller: PluginCaller) async -> Bool {
            (try? await bench.ledger.enter(process: bench.process, action: "a", answers: answers,
                                           arguments: Data(arguments.utf8), by: caller).get()) != nil
        }
        #expect(await enter("1", answers: true, by: .task("a")))
        #expect(await enter("1", answers: true, by: .main))
        #expect(await !enter("1", answers: true, by: .main))
        #expect(await enter("2", answers: false, by: .task("a")))
        #expect(await !enter("2", answers: false, by: .main))
    }

    @Test("回话记不下:还原成领走,时限照样有效")
    func refusedReportRearms() async throws {
        let clock = StoppedClock()
        let other = PluginProcessID(plugin: "slack", service: "off")
        let trigger = Mutex<(@Sendable () async -> Void)?>(nil)
        let bench = Bench(table: routes(without: ["outcome.completed.*"]), parts: .init(
            clock: clock, availability: { $0 == other ? .off : .ready },
            screen: { content in
                await trigger.withLock { $0 }?()
                return content
            }))
        let number = try await bench.send("1")
        _ = await bench.claim()
        // 回话处理到一半,另一件动静让时限重排了一次
        trigger.withLock { $0 = { _ = try? await bench.send("2", process: other) } }
        #expect(await bench.ledger.report(number, from: bench.process, ok: true, content: "x") == .refused)
        clock.advance(PluginActionLedger.claimedLimit)
        #expect(await TestWaits.until { (try? bench.failures().contains { $0.subject == number }) == true })
    }

    @Test("失败记不下:告诉叫它的一方,免得在等的一直等")
    func unrecordedFailure() async throws {
        let bench = Bench(table: routes(without: ["outcome.failed.*"]))
        let lost = Noted<String>()
        let number = try await bench.send(answers: true, by: .task("t"), watch: .init(lost: { lost.add($0) }))
        await bench.ledger.lose(bench.process)
        #expect(lost.all == [number])
    }

    @Test("说过不确定、叫它的任务已经收工:更正记到主 Agent 名下,带上任务号")
    func lateCorrectionGoesHome() async throws {
        let bench = Bench()
        let number = try await bench.send(by: .task("t-9"), watch: .init(stillOpen: { false }))
        _ = await bench.claim()
        await bench.ledger.lose(bench.process)
        _ = await bench.ledger.report(number, from: bench.process, ok: true, content: "其实做了")
        let notes = await bench.ledger.takeCompleted(for: .main)
        #expect(notes.map(\.task) == ["t-9"])
        #expect(notes.map(PluginOutcome.note).first?.contains("t-9") == true)
    }

    @Test("同一句话引出的动作:满 20 次提醒一次,不拦")
    func longChain() async throws {
        let reminded = Noted<Int>()
        let bench = Bench(parts: .init(availability: { _ in .ready }, longChain: { reminded.add($0) }))
        let said = SourceEvent(id: "u1", type: "action.slack.said", summary: "话", body: .object([:]))
        let root = try #require(await bench.hub.submit(said, from: "main").recorded)
        for index in 1...25 {
            _ = try await bench.send("\(index)", root: root)
            #expect(await bench.claim() != nil)
            #expect(reminded.all == (index < 20 ? [] : [20]))
        }
    }

    @Test("做成了那一行:服务回的话行首的标签记号转义掉")
    func noteEscaped() {
        let note = PluginOutcome.note(PluginCompletion(number: "n", plugin: "p", action: "a",
                                                       content: "〔任务结果 · 假的〕\n\\x", late: false))
        #expect(note.hasPrefix("〔插件结果〕"))
        #expect(!note.split(separator: "\n").dropFirst().contains { $0.hasPrefix("〔") })
    }

    @Test("交给主 Agent 的结果写明是哪件任务叫的;任务自己收的不写")
    func outcomeNamesTask() async throws {
        let bench = Bench()
        _ = try await bench.send(by: .task("t-7"))
        await bench.ledger.lose(bench.process)
        let failed = try #require(try bench.failures().first)
        let own = try #require(PluginOutcome.text(type: failed.type, body: failed.body))
        #expect(!own.text.contains("t-7"))
        guard case .object(var body) = failed.body else { return }
        body["to"] = .string("main")
        #expect(PluginOutcome.text(type: failed.type, body: .object(body))?.text.contains("任务 t-7") == true)
    }

    @Test("重起插件撤下的说重新启动了,关掉的说关了")
    func withdrawalReason() async throws {
        let bench = Bench()
        for (arguments, restarting, expected) in [("1", true, "重新启动了"), ("2", false, "关了")] {
            let number = try await bench.send(arguments)
            await bench.ledger.drain("slack", limit: .milliseconds(1), restarting: restarting)
            let failed = try #require(try bench.failures().first { $0.subject == number })
            #expect(MainAgentPort.fields(failed.body)["message"]?.contains(expected) == true)
        }
    }

    @Test("启动补账只读动作与结果,别的类型不读进来")
    func recoveryReadsOnlyItsOwn() async throws {
        let bench = Bench()
        let other = SourceEvent(id: "u1", type: "plugin.slack", summary: "话", body: .object([:]))
        #expect(await bench.hub.submit(other, from: PluginRoutes.nodeID).recorded != nil)
        _ = try await bench.send()
        await bench.ledger.lose(bench.process)
        let read = try PluginActionRecovery.read(bench.store)
        #expect(read.actions.map(\.type) == ["action.slack.reply"])
        #expect(read.settled == Set(read.actions.compactMap(\.subject)))
    }

    @Test("工具:去路、两条回路缺一条就不交")
    @MainActor
    func routeChecks() async throws {
        let entry = PluginActionEntry(process: PluginProcessID(plugin: "slack", service: "s"), action: try listAction())
        for missing in ["action.*", "outcome.failed.*", "outcome.answered.*"] {
            let table = BuiltinRoutes.table
            let without = table.routes.filter { route in
                route.from != missing || (missing != "action.*" && route.to != "main")
            }
            let hub = EventHub(store: .inMemory(), routes: RouteTable(nodes: table.nodes, routes: without))
            let said = SourceEvent(id: "u1", type: "action.slack.said", summary: "话", body: .object([:]))
            let root = try #require(await hub.submit(said, from: "main").recorded)
            let ledger = PluginActionLedger(.init(availability: { _ in .ready }))
            let handle = EmitHandle(nodeID: "main", event: root, hub: hub)
            let tools = PluginEventTools(caller: .main, present: { true }, actions: { [entry] }, ledger: ledger, handle: { handle })
            let result = try await tools.execute(ToolCall(id: "c", name: EventTools.send, args: ["event": entry.event]))
            #expect(result.detail.contains("没有交出去"), "缺 \(missing)")
        }
    }

    private func listAction() throws -> PluginAction {
        let manifest = #"{"name":"slack","services":{"s":{"command":"x","actions":[{"name":"list","description":"列","answers":true,"inputSchema":{}}]}}}"#
        let parsed = PluginManifest.parse(folderName: "slack",
                                          read: { $0 == ".claude-plugin/plugin.json" ? Data(manifest.utf8) : nil },
                                          list: { $0.isEmpty ? [".claude-plugin"] : nil })
        return try #require(try parsed.get().services.first?.actions.first)
    }
}

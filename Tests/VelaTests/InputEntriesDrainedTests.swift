import EventCore
import Foundation
import TaskBoard
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 入口「交完了」的多方订阅:按登记先后同步调用;组装根那条(放指点)先登记,仍按原来的时机、排在后来者之前。
@MainActor
@Suite("入口交完的通知", .timeLimit(.minutes(5)))
struct InputEntriesDrainedTests {
    /// 记下调用先后;每记一条叫醒在等的
    @MainActor
    final class Log {
        private(set) var entries: [String] = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func add(_ entry: String) {
            entries.append(entry)
            let ready = waiters
            waiters = []
            ready.forEach { $0.resume() }
        }

        /// 等到条件成立。条件一直不成立(实现退化)时,到上限(默认 5 秒)记一条失败、不再等
        func until(_ condition: @escaping () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.boundedOnMain(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
        }

        private func unboundedUntil(_ condition: () -> Bool) async {
            while !condition() { await withCheckedContinuation { waiters.append($0) } }
        }
    }

    @Test("两个订阅方:每次交完都按登记先后各调一次,调时入口确实已交完")
    func handlersInRegistrationOrder() async {
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let entries = InputEntries(hub: hub)
        let log = Log()
        entries.onDrained { log.add("甲:\(entries.isDrained)") }
        entries.onDrained { log.add("乙:\(entries.isDrained)") }
        entries.open() // 没攒着的:开了就算交完
        #expect(log.entries == ["甲:true", "乙:true"])
        entries.typed("一")
        await log.until { log.entries.count == 4 }
        #expect(log.entries == ["甲:true", "乙:true", "甲:true", "乙:true"])
    }

    @Test("组装根的放指点仍在交完时触发,排在后登记的订阅方之前")
    func assemblyHandlerFirst() async {
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let feed = ChatFeed()
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let main = MainAgentRunner(model: WorkerAgentPoolTests.Model([WorkerAgentPoolTests.say("好")]), tools: tools,
                                   status: AgentAssemblyTests.Panel(), feed: feed)
        let log = Log()
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: [],
                                         approvals: TaskCardApprover(), sessions: AgentSessions(),
                                         releasePointing: { _ in log.add("放指点") }))
        agents.entries.onDrained { log.add("后来者") }
        // 带一处指点的一句话(批 1):主 Agent 没接上(不会开跑)、没有在途任务,交完就放
        agents.utterance(CapturedUtterance(transcript: "这个", said: "这个", selection: "", pointedCount: 1, pointedOwner: 1))
        agents.entries.open()
        await log.until { log.entries.contains("后来者") }
        #expect(log.entries == ["放指点", "后来者"])
    }
}

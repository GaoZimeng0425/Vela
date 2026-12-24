import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestWaits
@testable import Vela

/// 重新加载去掉一种 Agent 时正好在往那里派活:失败由它发不出去,要以 app 的名义补上,卡不停在「已派」
@MainActor
@Suite("重新加载:正在派的那件", .timeLimit(.minutes(1)))
struct WorkerReloadGoneTests {
    private func events(_ store: EventStore) -> [SubscriberEvent] {
        (try? store.events(in: 0...Int.max).events) ?? []
    }

    /// rewrite 节点先不取件;派活记下之后换掉运行器与路由表,再接上让它取
    private func removeRewrite(_ rig: DispatchRig, dispatch: () async throws -> Void) async throws {
        let pool = rig.rig.pool
        await rig.rig.hub.disconnect("rewrite")
        try await dispatch()
        pool.replaceRunners(pool.runners.values.filter { $0.profile.id != "rewrite" })
        await rig.rig.hub.install(BuiltinRoutes.defaultTable(workers: ["desktop"]))
        await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: pool))
    }

    @Test("主 Agent 派的:补一条失败,读得到,卡上「谁在做」不记 app,重启扫描不再补")
    func mainDispatch() async throws {
        let rig = try await DispatchRig.make(TaskScriptModel())
        try await removeRewrite(rig) { await rig.dispatch("t1", kind: "rewrite") }
        try await rig.done("t1")
        let failed = rig.events("task.failed")
        #expect(failed.count == 1 && failed.first?.source == BuiltinRoutes.appSource)
        #expect(rig.column("t1") == .failed && rig.rig.board.card(taskID: "t1")?.worker == nil)
        let read = try rig.rig.store.deliveries(for: TaskRouteRules.mainNodeID).map(\.seq)
        #expect(read.contains(failed.first?.seq ?? -1))
        #expect(try UnfinishedTasks.find(in: rig.rig.store.events(in: 0...Int.max)).isEmpty)
    }

    @Test("别的任务派的:派活方读到原因、接着做完")
    func workerDispatch() async throws {
        let model = TaskScriptModel()
        model.script("t1", [DispatchRig.send("rewrite", "甲"), DispatchRig.say("等它"), DispatchRig.say("收口")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 1 }
        try await removeRewrite(rig) {
            model.release("t1", 1)
            try await rig.until { model.requests("t1").count == 2 }
        }
        try await rig.done("t1")
        #expect(model.requests("t1").contains { "\($0.items)".contains("没有 rewrite 这种干活 Agent") })
        #expect(rig.events("task.failed").count == 1 && rig.column("c1") == .failed)
    }

    @Test("组装根的补发口只收任务失败", arguments: ["task.completed", "task.desktop", "input.typed", "webhook.ci"])
    func reissueTakesOnlyFailures(type: String) async throws {
        let store = EventStore.inMemory()
        // 路由表没写 app 节点:hub 自己不拦
        let hub = EventHub(store: store, routes: RouteTable(nodes: [:], routes: []))
        let parent = try #require(await hub.receive(SourceEvent(id: "p", type: "task.desktop", subject: "t1"), from: "main"))
        let reissue = AgentAssembly.appFailureReissue(hub: hub)
        #expect(await reissue(SourceEvent(id: "x", type: type, subject: "t1"), parent) == nil)
        #expect(events(store).count == 1)
        #expect(await reissue(SourceEvent(id: "y", type: "task.failed", subject: "t1"), parent)?.source == BuiltinRoutes.appSource)
    }

    @Test("别的原因的结果被拒收,不走补发")
    func normalResultNotReissued() async throws {
        let model = TaskScriptModel()
        model.script("t1", [nil], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1", kind: "rewrite")
        try await rig.until { model.requests("t1").count == 1 }
        await rig.rig.hub.install(BuiltinRoutes.defaultTable(workers: ["desktop"]))
        model.release("t1", 1)
        try #require(await TestWaits.untilOnMain(within: .seconds(5)) { rig.rig.pool.running.isEmpty })
        await rig.rig.pool.drainEmits()
        #expect(rig.events("task.failed").isEmpty && rig.events("task.completed").isEmpty)
    }
}

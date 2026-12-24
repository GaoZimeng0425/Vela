import AgentCore
import EventCore
import Foundation
import Session
import StatusSurface
import TaskBoard
import Testing
@testable import Vela

/// 屏幕全机同一时刻只归一个 Agent:任务池与主 Agent 用同一份占用登记
@MainActor
@Suite("干活任务与屏幕占用", .timeLimit(.minutes(1)))
struct WorkerScreenOccupancyTests {
    private let pool = WorkerAgentPoolTests()

    @Test("主 Agent 占着屏幕:会动屏幕的任务排着,一放就开工;开工到结束由任务占着,结束放开")
    func queuesBehindMain() async throws {
        let model = WorkerAgentPoolTests.Model([WorkerAgentPoolTests.say("做完了")], holding: [1])
        let screen = ScreenOccupancy()
        _ = screen.claim(.init(id: "main", label: "主 Agent"))
        let rig = await pool.makeRig(model, screen: screen)
        await rig.hub.receive(SourceEvent(id: "d-t1", type: "task.desktop", subject: "t1",
                                          body: .object(["instruction": .string("打开备忘录")])), from: "main")
        try await rig.until { rig.pool.waitingTaskIDs == ["t1"] }
        #expect(model.requests.isEmpty)
        screen.release(id: "main")
        try await rig.until { model.requests.count == 1 }
        #expect(screen.holder?.id == "t1")
        #expect(screen.holder?.label.contains("打开备忘录") == true)
        model.release(1)
        try await rig.until { rig.board.card(taskID: "t1")?.column == .completed }
        await rig.pool.drainEmits()
        #expect(screen.holder == nil)
    }

    @Test("主 Agent 的本机工具目录 = 自己那几个 + 执行类那一套;main.json 的 tools 名单照旧收得窄")
    func mainToolCatalog() async {
        let own = MainAgentTools(kinds: [(id: "desktop", summary: "操作电脑")], board: TaskLedger(), port: nil)
        let local = AgentAssembly.mainLocalTools(own: own, execution: WorkerAgentPoolTests.Tools())
        let execution = WorkerAgentPoolTests.Tools().specs.map(\.name)
        #expect(local.specs.map(\.name) == own.specs.map(\.name) + execution)
        let narrowed = AgentProfile(id: "main", summary: "主", systemPrompt: "p", toolNames: ["dispatch_task"])
        let model = WorkerAgentPoolTests.Model([WorkerAgentPoolTests.say("好")])
        let main = MainAgentRunner(profile: narrowed, model: model, tools: local, status: Silent())
        main.receive(.person(id: "event:1", source: .text, transcript: "你好"))
        await main.settle()
        #expect(model.requests.first?.tools.map(\.name) == ["dispatch_task"])
    }

    private final class Silent: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    @Test("任务出错收尾也放开屏幕")
    func releasesOnFailure() async throws {
        let model = WorkerAgentPoolTests.Model([WorkerAgentPoolTests.click], holding: [1])
        let screen = ScreenOccupancy()
        let rig = await pool.makeRig(model, screen: screen)
        await rig.hub.receive(SourceEvent(id: "d-t1", type: "task.desktop", subject: "t1",
                                          body: .object(["instruction": .string("打开备忘录")])), from: "main")
        try await rig.until { model.requests.count == 1 }
        #expect(screen.holder?.id == "t1")
        rig.pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.board.card(taskID: "t1")?.column == .stopped }
        await rig.pool.drainEmits()
        #expect(screen.holder == nil)
    }
}

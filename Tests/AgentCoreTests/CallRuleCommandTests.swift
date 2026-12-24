import Foundation
import SessionCore
import Testing
import TestWaits
@testable import AgentCore

/// 一步里排几条普通命令(ADR-0026 第 7 节,2026-12-24 修订):`run_script` 的声明是「要看最新屏幕」,但不对界面动手的
/// 普通命令不占「一步只做一个会改屏幕的动作」那个名额,几条按顺序挨个执行;跑过命令之后这一步不再做会改屏幕的动作
@Suite("循环:一步里的普通命令", .timeLimit(.minutes(1)))
struct CallRuleCommandTests {
    private static let afterScreenAction = ToolResult(effect: .refused, detail: "未执行:一步只做一个会改屏幕的动作")
    private static let afterCommand = ToolResult(effect: .refused, detail: "未执行:同一步里前面排了命令,屏幕可能变了——看过最新屏幕再做这个动作")
    private static let afterSteer = ToolResult(effect: .refused, detail: "未执行:刚收到新的话,先看过再决定要不要跑这条命令")

    private func script(_ id: String, _ command: String) -> ToolCall {
        ToolCall(id: id, name: "run_script", args: ["command": command])
    }

    /// 照目录声明定处置:look 可并行,find_control 挨个,其余(run_script、click)默认
    private func verdicts(_ calls: [ToolCall]) async throws -> [CallVerdict?] {
        let events = LoopEvents()
        CallRule(events)
        let specs = [ToolSpec(name: "look", description: "看", parameters: [], needsFreshObservation: false, runsConcurrently: true),
                     ToolSpec(name: "find_control", description: "找", parameters: [], needsFreshObservation: false),
                     ToolSpec(name: "run_script", description: "跑命令", parameters: []),
                     ToolSpec(name: "click", description: "点", parameters: [])]
        let plan = try await events.emit(PlanCalls(step: 1, calls: calls, declarations: AgentLoop.declarations(for: calls, in: specs)))
        return calls.indices.map { plan.verdicts[$0] }
    }

    @Test("几条普通命令排在同一步:都执行,挨个来;夹在中间的只读调用照常")
    func plainCommandsAllRun() async throws {
        let plan = try await verdicts([script("a", "git status"), script("b", "ls ~/Desktop"), ToolCall(id: "c", name: "look"),
                                       script("d", "wc -l notes.txt")])
        #expect(plan == [.run, .run, .runTogether, .run])
    }

    @Test("会动界面的命令照旧算会改屏幕的动作:执行它,后面的不执行")
    func scriptedScreenActionEndsTheStep() async throws {
        let plan = try await verdicts([script("a", "osascript -e 'beep'"), script("b", "git status")])
        #expect(plan == [.run, .skip(Self.afterScreenAction)])
    }

    @Test("跑过命令之后不再做会改屏幕的动作(命令可能改了屏幕,如 open -a):它和它后面的都不执行")
    func screenActionAfterCommandWaits() async throws {
        let plan = try await verdicts([script("a", "open -a Safari"), ToolCall(id: "b", name: "click"), script("c", "git status")])
        #expect(plan == [.run, .skip(Self.afterCommand), .skip(Self.afterScreenAction)])
        // 会动界面的命令同样是会改屏幕的动作
        let scripted = try await verdicts([script("a", "open -a Safari"), script("b", "osascript -e 'beep'")])
        #expect(scripted == [.run, .skip(Self.afterCommand)])
    }

    @Test("没有命令时照旧:只读调用后面的点击照常执行,点击后面的命令不执行")
    func withoutCommandNothingChanges() async throws {
        let plan = try await verdicts([ToolCall(id: "a", name: "find_control"), ToolCall(id: "b", name: "click"), script("c", "git status")])
        #expect(plan == [.run, .run, .skip(Self.afterScreenAction)])
    }

    @Test("没写命令的 run_script 认不出动不动界面:按会改屏幕的算")
    func missingCommandStaysCautious() async throws {
        let plan = try await verdicts([ToolCall(id: "a", name: "run_script"), script("b", "git status")])
        #expect(plan == [.run, .skip(Self.afterScreenAction)])
    }

    @Test("在循环里:三条命令只花一步,前一条跑完才开始下一条,结果按顺序回喂")
    func commandsRunInTurn() async throws {
        let tools = LoopBatchTests.HoldTools(fresh: ["run_script"])
        let calls = [script("a", "git status"), script("b", "ls"), script("c", "pwd")]
        let model = ScriptedLoopModel([ScriptedBeat(reply: AssistantMessage(text: "", calls: calls)), .say("好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys")
        let session = try makeSession()
        async let done = loop.run(session, opening: [OpeningInput(id: nil, text: "任务")]) // 子任务:测试到时限被取消时循环跟着取消
        for id in ["a", "b", "c"] {
            #expect(await tools.waitStarted([id]))
            #expect(tools.started == [id])
            tools.release(id)
        }
        let outcome = try await done
        #expect(outcome.finalText == "好")
        #expect(tools.finishedOrder == ["a", "b", "c"])
        #expect(session.toolResults.map(\.id) == ["a", "b", "c"])
        #expect(model.requests.count == 2)
    }

    @Test("排着的命令还没跑完时用户插了话:在跑的那条跑完,剩下的不执行,下一步读到插话")
    func steerHoldsRemainingCommands() async throws {
        let world = try makeWorld()
        let tools = LoopBatchTests.HoldTools(fresh: ["run_script"])
        let calls = [script("a", "git status"), script("b", "ls"), script("c", "pwd")]
        let model = ScriptedLoopModel([ScriptedBeat(reply: AssistantMessage(text: "", calls: calls)), .say("好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", inbox: world.inbox)
        async let done = loop.run(world.session, opening: [OpeningInput(id: nil, text: "任务")]) // 子任务:测试到时限被取消时循环跟着取消
        #expect(await tools.waitStarted(["a"]))
        try world.inbox.steer("先别跑了", id: "s")
        tools.release("a")
        let outcome = try await done
        #expect(outcome.finalText == "好")
        #expect(tools.finishedOrder == ["a"])
        let results = world.session.toolResults
        #expect(results.map(\.id) == ["a", "b", "c"])
        #expect(results[1].result == Self.afterSteer && results[2].result == Self.afterSteer)
        #expect(model.requests.last?.items.contains(.user("先别跑了")) == true)
    }

    @Test("一步里几条命令都失败只算失败一次:模型看得到报错、还能换做法;连着三步都失败才收口")
    func failuresInOneStepCountOnce() async throws {
        let step = { (n: Int) in ScriptedBeat(reply: AssistantMessage(text: "", calls: (1...3).map { script("\(n)-\($0)", "du \(n)\($0)") })) }
        let tools = ScriptedTools(specs: ["run_script"], behavior: ["run_script": .failed("超时")])
        let once = AgentLoop(model: ScriptedLoopModel([step(1), .say("改用后台跑")]), tools: tools, sensors: nil, system: "sys")
        let recovered = try await once.run(try makeSession(), opening: [OpeningInput(id: nil, text: "任务")])
        #expect(!recovered.stuck && recovered.finalText == "改用后台跑")

        let model = ScriptedLoopModel([step(1), step(2), step(3), .say("不该到这里")])
        let stuck = try await AgentLoop(model: model, tools: tools, sensors: nil, system: "sys")
            .run(try makeSession(), opening: [OpeningInput(id: nil, text: "任务")])
        #expect(stuck.stuck && stuck.stuckReason == .repeatedFailure)
        #expect(model.requests.count == 3)
    }

    @Test("排着的命令里一条放行被拒:前面的真结果留着,它和后面的各补一条,后面的没有执行")
    func deniedCommandStopsTheRest() async throws {
        /// 第二条命令放行被拒,其余成功
        final class DenySecond: ToolExecuting, @unchecked Sendable {
            let specs = [ToolSpec(name: "run_script", description: "跑命令", parameters: [])]
            let ran = LoopEventsTests.Trail()
            func execute(_ call: ToolCall) async throws -> ToolResult {
                if call.id == "b" { throw GateDenied(reason: "执行命令?") }
                ran.note(call.id)
                return .success("\(call.id) 完成")
            }
        }
        let tools = DenySecond()
        let calls = [script("a", "git status"), script("b", "rm x"), script("c", "pwd")]
        let session = try makeSession()
        let loop = AgentLoop(model: ScriptedLoopModel([ScriptedBeat(reply: AssistantMessage(text: "", calls: calls))]), tools: tools,
                             sensors: nil, system: "sys")
        await #expect(throws: LoopAborted.self) { try await loop.run(session, opening: [OpeningInput(id: nil, text: "任务")]) }
        #expect(tools.ran.all == ["a"])
        let results = session.toolResults
        #expect(results.map(\.id) == ["a", "b", "c"])
        #expect(results[0].result == .success("a 完成"))
        #expect(!results[1].result.ok && !results[2].result.ok)
    }
}

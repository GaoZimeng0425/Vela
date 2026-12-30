import AgentCore
import Foundation
import ScreenContext
import Testing
import TestWaits
@testable import Session

/// 后台命令按运行隔离(与 TaskTarget 同一个做法):WorkerAgentRunner 每次运行新建一份登记处,包进这次运行的任务树,
/// 工具里读得到;运行结束——完成、失败、被停都一样——把它起的后台命令全部终止;装配没给工厂的运行不包,工具里读到 nil。
@MainActor
@Suite("后台命令的运行链路", .timeLimit(.minutes(5)))
struct BackgroundScriptsRunTests {
    /// 记下被怎么调的假登记处
    final class Ledger: BackgroundScripting, @unchecked Sendable {
        private let lock = NSLock()
        private var started: [String] = []
        private var terminations = 0

        func start(_ command: String, writeFolders: [String]) async -> String {
            lock.withLock { started.append(command) }
            return "job-\(lock.withLock { started.count })"
        }

        func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome { .finished(exitCode: 0, output: "") }
        func stop(_ job: String) async -> BackgroundScriptStop { .unknown }
        func terminateAll() async { lock.withLock { terminations += 1 } }

        var commands: [String] { lock.withLock { started } }
        var terminated: Int { lock.withLock { terminations } }
    }

    /// 每次运行造一份新的登记处
    final class Factory: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [Ledger] = []
        func make() -> any BackgroundScripting {
            let ledger = Ledger()
            lock.withLock { made.append(ledger) }
            return ledger
        }

        var all: [Ledger] { lock.withLock { made } }
    }

    /// 工具执行时读到的登记处(nil 也记);wait_script 照登记处起一条后台命令
    final class Probe: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Ledger?] = []
        var specs: [ToolSpec] {
            [ToolSpec(name: "wait_script", description: "", parameters: []), ToolSpec(name: "click", description: "", parameters: [])]
        }

        func execute(_ call: ToolCall) async throws -> ToolResult {
            let ledger = BackgroundScripts.current as? Ledger
            lock.withLock { seen.append(ledger) }
            if let ledger, call.name == "wait_script" { _ = await ledger.start("du") }
            return .success("\(call.name) 完成")
        }

        var all: [Ledger?] { lock.withLock { seen } }
    }

    private func runner(probe: Probe, model: ControlledModel, factory: Factory?, maxSteps: Int = 30) -> WorkerAgentRunner {
        WorkerAgentRunner(
            profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: probe,
            sensors: ScreenSensor(snapshot: { AXSnapshot(appName: "访达", pid: 1) }),
            approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 },
            maxSteps: maxSteps, backgroundScripts: factory?.make)
    }

    private static let task = WorkerTask(taskID: "t-bg", kind: "desktop", instruction: "等后台的活", triggerSeq: 1, rootSeq: 1)

    @Test("完成的运行:一件任务一份登记处,工具里读得到;结束后它被终止一次;再跑一件是新的一份;外面读到 nil")
    func completedRuns() async {
        let factory = Factory()
        let probe = Probe()
        // 两次运行各走一遍「等后台的活 → 点一下 → 收口」:受控模型按请求次序回,同一份两次运行接着用
        let model = ControlledModel([
            ControlledModel.call("wait_script"), ControlledModel.call("click"), ControlledModel.say("好了"),
            ControlledModel.call("wait_script"), ControlledModel.call("click"), ControlledModel.say("好了"),
        ])
        let worker = runner(probe: probe, model: model, factory: factory)
        for _ in 0..<2 {
            let result = await worker.run(Self.task) { _ in }
            guard case .completed = result.outcome else {
                Issue.record("应完成,实际:\(result.outcome)")
                return
            }
        }
        guard factory.all.count == 2, probe.all.count == 4 else {
            Issue.record("应为两件任务两份登记处、四次工具调用,实际:\(factory.all.count) 与 \(probe.all.count)")
            return
        }
        #expect(probe.all[0] === factory.all[0] && probe.all[1] === factory.all[0])
        #expect(probe.all[2] === factory.all[1] && probe.all[3] === factory.all[1])
        #expect(factory.all.map(\.commands) == [["du"], ["du"]])
        #expect(factory.all.map(\.terminated) == [1, 1])
        #expect(BackgroundScripts.current == nil)
    }

    @Test("失败的运行(步数用尽):结束时照样终止")
    func failedRun() async {
        let factory = Factory()
        let model = ControlledModel([ControlledModel.call("wait_script"), ControlledModel.call("wait_script")])
        let result = await runner(probe: Probe(), model: model, factory: factory, maxSteps: 1).run(Self.task) { _ in }
        guard case .failed = result.outcome else {
            Issue.record("应失败,实际:\(result.outcome)")
            return
        }
        #expect(factory.all.count == 1 && factory.all[0].terminated == 1)
    }

    @Test("被停止的运行:结束时照样终止")
    func stoppedRun() async {
        let factory = Factory()
        let model = ControlledModel([ControlledModel.call("wait_script"), ControlledModel.say("好了")], holding: [2])
        let worker = runner(probe: Probe(), model: model, factory: factory)
        let run = Task { await worker.run(Self.task) { _ in } }
        await model.waitForRequests(2) // 模型在回第二条时被按住
        run.cancel()
        guard let result = await TestWaits.value(run) else {
            Issue.record("运行没在上限内结束")
            return
        }
        guard case .failed(.stopped, _) = result.outcome else {
            Issue.record("应按已停止收场,实际:\(result.outcome)")
            return
        }
        #expect(factory.all.count == 1 && factory.all[0].terminated == 1)
    }

    @Test("装配没给工厂的运行:工具里读到 nil(放不了后台)")
    func noFactory() async {
        let probe = Probe()
        let model = ControlledModel([ControlledModel.call("wait_script"), ControlledModel.say("好了")])
        _ = await runner(probe: probe, model: model, factory: nil).run(Self.task) { _ in }
        #expect(probe.all.count == 1 && probe.all[0] == nil) // 这一次运行只有 wait_script 一个调用
    }
}

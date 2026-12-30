import AgentCore
import Foundation
import SessionCore
import Testing
import TestWaits
@testable import Session

/// 前台用完了告诉用户(ADR-0025 第 9 节):一次运行报一次起、一次止,完成、失败、被停都一样
@MainActor
@Suite("前台用完的告知", .timeLimit(.minutes(5)))
struct ForegroundRunReportTests {
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ForegroundEvent] = []
        var all: [ForegroundEvent] { lock.withLock { items } }
        func add(_ event: ForegroundEvent) { lock.withLock { items.append(event) } }
        /// 去掉「谁在用」,只看起止
        var shape: [String] {
            all.map { event in
                switch event {
                case .began: "began"
                case .ended(_, let apps, let used): "ended \(apps.joined(separator: ",")) \(used)"
                }
            }
        }
    }

    struct Tools: ToolExecuting {
        var effect: ActionEffect?
        let specs = ["press_key"].map { ToolSpec(name: $0, description: $0, parameters: []) }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            effect.map { ToolResult(effect: $0, detail: "没投出去") } ?? .success("ok")
        }
    }

    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "按一下", triggerSeq: 1, rootSeq: 1)
    private static let front = ControlledModel.call("press_key", ["key": "tab", "foreground": "true"])

    private func runner(_ model: ControlledModel, events: Events, permissions: PermissionState,
                        effect: ActionEffect? = nil, maxSteps: Int = 30) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: Tools(effect: effect),
                          sensors: BlankScreenSensor(), approvals: TaskCardApprover(), permissions: permissions,
                          frontmostBundleID: { nil }, landing: { $0 }, modelName: "m",
                          landingName: { "备忘录" }, maxSteps: maxSteps, onForeground: { events.add($0) })
    }

    @Test("自动放行与始终允许过的一样报:用了两次也只报一次起、一次止",
          arguments: [PermissionState(mode: .autoApprove), PermissionState(alwaysRules: ["foreground"])])
    func completedReportsOnce(permissions: PermissionState) async {
        let events = Events()
        let model = ControlledModel([Self.front, Self.front, ControlledModel.say("好了")])
        let result = await runner(model, events: events, permissions: permissions).run(task) { _ in }
        #expect(result.outcome == .completed(conclusion: "好了"))
        #expect(events.shape == ["began", "ended 备忘录 true"])
    }

    @Test("运行失败(步数用完)也报一次")
    func failedReportsOnce() async {
        let events = Events()
        let run = runner(ControlledModel([Self.front]), events: events, permissions: PermissionState(mode: .autoApprove),
                         maxSteps: 2)
        let result = await run.run(task) { _ in }
        guard case .failed = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(events.shape == ["began", "ended 备忘录 true"])
    }

    @Test("运行被停也报一次")
    func stoppedReportsOnce() async {
        let events = Events()
        let model = ControlledModel([Self.front, ControlledModel.say("不该到")], holding: [2])
        let worker = runner(model, events: events, permissions: PermissionState(mode: .autoApprove))
        let run = Task { await worker.run(task) { _ in } }
        await model.waitForRequests(2)
        #expect(events.shape == ["began"])
        run.cancel()
        let result = await TestWaits.value(run)
        #expect(result?.outcome == .failed(.stopped, detail: nil))
        #expect(events.shape == ["began", "ended 备忘录 true"])
    }

    @Test("动作被拦下、没投出去:收尾照报,但写明没用上", arguments: [ActionEffect.refused, .rejected])
    func nothingDelivered(effect: ActionEffect) async {
        let events = Events()
        let model = ControlledModel([Self.front, ControlledModel.say("算了")])
        _ = await runner(model, events: events, permissions: PermissionState(mode: .autoApprove), effect: effect)
            .run(task) { _ in }
        #expect(events.shape == ["began", "ended 备忘录 false"])
    }

    @Test("主 Agent 的一轮:收尾走两处,只报一次")
    func mainReportsOnce() async {
        let events = Events()
        // 第一下时还没看过屏幕、认不出目标,被挡在门控前;看过之后第二下才算
        let model = LedgerScriptedModel([Self.front, Self.front, AgentCore.AssistantMessage(text: "好了")])
        let main = MainAgentRunner(
            model: model, tools: Tools(), status: LedgerSilentPanel(), sessions: AgentSessions(), feed: ChatFeed(),
            permissions: PermissionState(mode: .autoApprove),
            desktop: DesktopAccess(sensors: BlankScreenSensor(), landingName: { "备忘录" },
                                   drivesScreen: { _ in true }, onForeground: { events.add($0) }))
        await main.run(typed: "按一下")
        #expect(events.all == [.began(by: "主 Agent"), .ended(by: "主 Agent", apps: ["备忘录"], used: true)])
    }
}

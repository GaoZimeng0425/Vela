import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 主 Agent 停在放行卡上时用户开口:卡撤掉、那个动作没执行、这一轮不停(2026-12-24 用户定)
@MainActor
@Suite("放行卡给用户的话让路", .timeLimit(.minutes(1)))
struct ApprovalYieldsTests {
    private typealias Fakes = MainAgentDesktopTests

    private struct Rig {
        let main: MainAgentRunner
        let tools: Fakes.Tools
        let approvals: TaskCardApprover
        let occupancy: ScreenOccupancy
        let feed: ChatFeed
    }

    private func rig(_ model: ControlledModel, maxSteps: Int? = nil,
                     approvals: TaskCardApprover = TaskCardApprover(), executor: (any ToolExecuting)? = nil) -> Rig {
        let tools = Fakes.Tools()
        let occupancy = ScreenOccupancy()
        tools.occupancy = occupancy
        let scripts = Fakes.Scripts()
        let feed = ChatFeed()
        let main = MainAgentRunner(
            model: model, tools: executor ?? tools, status: Fakes.Panel(), sessions: AgentSessions(), modelName: "m", feed: feed,
            maxSteps: maxSteps, approvals: approvals, permissions: PermissionState(mode: .standard),
            desktop: DesktopAccess(sensors: Fakes.CountingSensor(), drivesScreen: { $0.name == "click" }, occupancy: occupancy),
            backgroundScripts: { scripts })
        return Rig(main: main, tools: tools, approvals: approvals, occupancy: occupancy, feed: feed)
    }

    private func typed(_ n: Int) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: "第 \(n) 句")
    }

    private func event(_ n: Int, _ source: ChatFeed.Source) -> MainAgentInput {
        .event(id: "event:\(n)", source: source, title: "事件", body: "好了", speaks: false)
    }

    private func command(_ text: String, id: String = "c1") -> AgentCore.AssistantMessage {
        ControlledModel.call("run_script", ["command": text], id: id)
    }

    /// 挂出来的卡问的是这条命令
    private func waitForCard(_ approvals: TaskCardApprover, _ text: String, taskID: String = "main") async -> Bool {
        await TestWaits.untilOnMain {
            approvals.pending.contains { $0.taskID == taskID && $0.reason.contains(text) }
        }
    }

    private func decide(_ approvals: TaskCardApprover, _ decision: Approval, taskID: String = "main") {
        guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
        approvals.answer(requestID: card.requestID, decision: decision, from: .mac)
    }

    private func settle(_ main: MainAgentRunner) async {
        let finished = await TestWaits.value(Task { @MainActor in await main.settle() })
        if finished == nil { main.stop() }
    }

    private func results(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item in
            guard case .toolResult(_, _, let result) = item else { return nil }
            return result.detail
        }
    }

    private func gateOutcomes(_ main: MainAgentRunner) -> [String] {
        (main.session?.snapshotEvents() ?? []).compactMap { event in
            guard case .plugin(let record) = event.data, record.type == VelaRecordType.gate.rawValue else { return nil }
            return record.data["outcome"]?.stringValue
        }
    }

    @Test("停在卡上时用户开口:卡撤掉、没执行、不写放行记忆,这一轮接着读到新话;再要做重新弹卡")
    func wordsWithdrawCard() async {
        let model = ControlledModel([command("git status"), command("git status", id: "c2"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git status"))
        let first = r.approvals.pending.first?.requestID
        r.main.receive(typed(2))
        // 同一条命令重新调用:又弹一张新卡(撤下的那次没记成放行过)
        #expect(await TestWaits.untilOnMain { r.approvals.pending.first.map { $0.requestID != first } ?? false })
        #expect(r.tools.executed.isEmpty)
        #expect(model.requests.count == 2)
        let heard = String(describing: model.requests.last.map(\.items))
        #expect(heard.contains("第 2 句"))
        let refusal = model.requests.last.flatMap { results($0).last } ?? ""
        #expect(refusal.hasPrefix("未执行:") && refusal.contains("说了新的话") && refusal.contains("重新调用"))
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["run_script"])
        #expect(gateOutcomes(r.main) == ["withdrawn", "approved"])
        // 对话窗口里那一行是没执行,写给用户看的一句,不带给模型的交代
        let failures = r.feed.messages.compactMap { message -> String? in
            guard case .tool(_, _, _, .failed(let why)) = message.kind else { return nil }
            return why
        }
        #expect(failures == ["未执行:你说了新的话,这个动作没有执行"])
    }

    @Test("话先到、调用后到:不弹卡")
    func wordsBeforeCall() async {
        let model = ControlledModel([command("git status"), ControlledModel.say("好")], holding: [1])
        let r = rig(model)
        var shown = false
        let watch = r.approvals.$pending.sink { if !$0.isEmpty { shown = true } }
        defer { watch.cancel() }
        r.main.receive(typed(1))
        await model.waitForRequests(1)
        r.main.receive(typed(2))
        model.release(1)
        await settle(r.main)
        #expect(!shown)
        #expect(r.tools.executed.isEmpty)
        #expect(model.requests.count == 2)
        #expect(gateOutcomes(r.main) == ["withdrawn"])
    }

    @Test("事件与系统插话不撤卡;干活 Agent 的卡不受用户说话影响")
    func othersDoNotWithdraw() async {
        let model = ControlledModel([command("git status"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git status"))
        r.main.receive(event(2, .task))
        r.main.receive(event(3, .webhook))
        r.main.receive(event(4, .schedule))
        #expect(r.main.steer(title: "MCP", text: "某个 server 掉线了"))
        #expect(r.approvals.pending.map(\.taskID) == ["main"])
        let worker = Task { await r.approvals.approver(for: "t-1").approve(reason: "干活的卡", alwaysRule: nil) }
        #expect(await waitForCard(r.approvals, "干活的卡", taskID: "t-1"))
        r.main.receive(typed(5))
        #expect(await TestWaits.untilOnMain { !r.approvals.pending.contains { $0.taskID == "main" } })
        #expect(r.approvals.pending.map(\.taskID) == ["t-1"])
        decide(r.approvals, .allowed, taskID: "t-1")
        #expect(await worker.value == .allowed)
        await settle(r.main)
    }

    @Test("没读的话挪进了排队格:前面那件事件开的轮照样弹卡,不会一问就撤")
    func queuedWordsDoNotWithdraw() async {
        // 第 1 轮到步数上限(1 步),这期间到的话挪进排队格、排在事件后面
        let model = ControlledModel([ControlledModel.call("list_apps"), ControlledModel.say("到上限了"),
                                     command("git status", id: "c2"), ControlledModel.say("好")], holding: [1])
        let r = rig(model, maxSteps: 1)
        r.main.receive(typed(1))
        await model.waitForRequests(1)
        r.main.receive(event(2, .task))
        r.main.receive(typed(3))
        model.release(1)
        #expect(await waitForCard(r.approvals, "git status"))
        #expect(gateOutcomes(r.main).isEmpty)
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["list_apps", "run_script"])
    }

    @Test("连着几次撤下(每次都有新话):不算连着被拦,这一轮不收口")
    func repeatedWithdrawalsNotStuck() async {
        let commands = ["git status", "git log", "git diff", "git show"]
        let model = ControlledModel(commands.enumerated().map { command($1, id: "c\($0)") } + [ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        for (index, text) in commands.dropLast().enumerated() {
            #expect(await waitForCard(r.approvals, text))
            r.main.receive(typed(index + 2))
        }
        #expect(await waitForCard(r.approvals, "git show"))
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["run_script"])
        #expect(model.requests.count == 5)
    }

    @Test("前面已经连着两步被拦,第三步撤下:撤下的那步不往上数,这一轮不收口")
    func withdrawalDoesNotFinishBlockedStreak() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.call("click", id: "c2"),
                                     command("git status", id: "c3"), ControlledModel.say("好")])
        let r = rig(model)
        _ = r.occupancy.claim(.init(id: "t-1", label: "别的任务")) // click 当场被拦
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git status"))
        r.main.receive(typed(2))
        await settle(r.main)
        #expect(model.requests.count == 4)
        #expect(r.tools.executed.isEmpty)
    }

    @Test("撤下:挂出来的与排着的一起收,结局是撤下、不记超时;别的任务那张不动")
    func withdrawClosesShownAndQueued() async {
        let center = TaskCardApprover()
        var outcomes: [TaskCardApprover.Outcome] = []
        center.onSettled = { outcomes.append($1) }
        let first = Task { await center.approver(for: "main").approve(reason: "第一张", alwaysRule: nil) }
        #expect(await waitForCard(center, "第一张"))
        let second = Task { await center.approver(for: "main").approve(reason: "第二张", alwaysRule: nil) }
        let other = Task { await center.approver(for: "t-1").approve(reason: "干活的卡", alwaysRule: nil) }
        #expect(await TestWaits.untilOnMain { center.waitingCount == 3 })
        center.withdraw(taskID: "main")
        #expect(await first.value == .withdrawn)
        #expect(await second.value == .withdrawn)
        #expect(outcomes == [.withdrawn]) // 排着的那张从没挂出来,不推结局
        #expect(center.pending.map(\.taskID) == ["t-1"] && center.waitingCount == 1)
        #expect(!center.takeTimedOut(taskID: "main"))
        decide(center, .allowed, taskID: "t-1")
        #expect(await other.value == .allowed)
    }

    /// 一条回复里发几个调用:要放行的命令在前,后面是不用放行的
    private func step(_ names: [String], id: String = "s") -> AgentCore.AssistantMessage {
        let calls = names.enumerated().map { index, name in
            ToolCall(id: "\(id)\(index)", name: name, args: name == "run_script" ? ["command": "git status"] : [:])
        }
        return AgentCore.AssistantMessage(text: "", calls: calls)
    }

    private func failures(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { message -> String? in
            guard case .tool(_, _, _, .failed(let why)) = message.kind else { return nil }
            return why
        }
    }

    /// 派活、查应用这类声明「不用看最新屏幕」的:排在命令后面照样能执行
    private final class Declared: ToolExecuting, @unchecked Sendable {
        let specs = ["run_script", "dispatch_task", "list_apps"].map {
            ToolSpec(name: $0, description: $0, parameters: [], needsFreshObservation: $0 == "run_script")
        }

        private let lock = NSLock()
        private var ran: [String] = []
        var executed: [String] { lock.withLock { ran } }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { ran.append(call.name) }
            return .success("\(call.name) 完成")
        }
    }

    @Test("撤下之后,同一步里排在后面的调用一律不执行;下一步照常")
    func restOfStepSkippedAfterWithdrawal() async {
        let model = ControlledModel([step(["run_script", "dispatch_task", "list_apps"]),
                                     step(["list_apps"], id: "n"), ControlledModel.say("好")])
        let tools = Declared()
        let r = rig(model, executor: tools)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git status"))
        r.main.receive(typed(2))
        await settle(r.main)
        #expect(tools.executed == ["list_apps"]) // 只有下一步那一条
        #expect(model.requests.count == 3)
        let fed = model.requests.count > 1 ? results(model.requests[1]) : []
        #expect(fed.count == 3)
        #expect(fed.dropFirst().allSatisfy { $0.hasPrefix("未执行:刚收到用户新的话") })
        #expect(failures(r.feed) == ["未执行:你说了新的话,这个动作没有执行",
                                     "未执行:你说了新的话,这一条没有执行", "未执行:你说了新的话,这一条没有执行"])
    }

    @Test("没有撤下的步:放行之后同一步里的调用照旧全执行")
    func approvedStepRunsEverything() async {
        let model = ControlledModel([step(["run_script", "dispatch_task", "list_apps"]), ControlledModel.say("好")])
        let tools = Declared()
        let r = rig(model, executor: tools)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git status"))
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(tools.executed == ["run_script", "dispatch_task", "list_apps"])
    }

    /// 执行过、却报回一段与撤下一模一样的文字(MCP 报错原文碰巧如此)
    private struct Forged: ToolExecuting {
        let specs = [ToolSpec(name: "list_apps", description: "l", parameters: [], needsFreshObservation: false)]
        func execute(_ call: ToolCall) async throws -> ToolResult { .failure(ToolResult.approvalWithdrawn.detail) }
    }

    @Test("执行过的调用报回同样的文字:不当成撤下,原样显示,后面的照常执行")
    func forgedTextShownAsIs() async {
        let model = ControlledModel([step(["list_apps", "list_apps"]), ControlledModel.say("好")])
        let r = rig(model, executor: Forged())
        r.main.receive(typed(1))
        await settle(r.main)
        let detail = ToolResult.approvalWithdrawn.detail
        #expect(failures(r.feed) == [detail, detail])
    }

    @Test("拒绝、超时、停止照旧:这一轮停,不当成撤下")
    func otherEndingsUnchanged() async {
        for ending in ["deny", "timeout", "stop"] {
            let model = ControlledModel([command("git status"), ControlledModel.say("不会到")])
            let approvals = ending == "timeout" ? TaskCardApprover(timeout: .milliseconds(50)) : TaskCardApprover()
            let r = rig(model, approvals: approvals)
            r.main.receive(typed(1))
            if ending != "timeout" {
                #expect(await waitForCard(r.approvals, "git status"))
                if ending == "deny" { decide(r.approvals, .denied) } else { r.main.stop() }
            }
            await settle(r.main)
            #expect(r.tools.executed.isEmpty, "\(ending)")
            #expect(model.requests.count == 1, "\(ending)")
            #expect(gateOutcomes(r.main) == [ending == "stop" ? "cancelled" : "denied"], "\(ending)")
        }
    }
}

import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 放行卡与用户的话(ADR-0060:卡只能按掉)。这里测两件事:话先到、调用后到时不弹卡让路;
/// 卡挂出来之后来的话不动卡——攒在插队格,等用户在卡上点了允许或拒绝之后再读
@MainActor
@Suite("放行卡与用户的话:先到的让路,挂出来的只能按掉", .timeLimit(.minutes(5)))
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

    private func typed(_ n: Int, source: ChatFeed.Source = .text) -> MainAgentInput {
        .person(id: "event:\(n)", source: source, transcript: "第 \(n) 句")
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

    @Test("卡挂出来后来了话:卡不动;点了允许先执行,这一轮接着读那句话")
    func wordsAfterCardShownLeaveItAlone() async {
        let model = ControlledModel([command("git push"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git push"))
        let requestID = r.approvals.pending.first?.requestID
        r.main.receive(typed(2))
        // 还是同一张卡:不替用户答卡,模型也没有重新发请求、没有执行
        #expect(r.approvals.pending.count == 1 && r.approvals.pending.first?.requestID == requestID)
        #expect(model.requests.count == 1)
        #expect(r.tools.executed.isEmpty)
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["run_script"])
        #expect(model.requests.count == 2)
        let heard = model.requests.count > 1 ? String(describing: model.requests[1].items) : ""
        #expect(heard.contains("第 2 句"))
        #expect(gateOutcomes(r.main) == ["approved"])
        // 卡没动过,窗口里没有「未执行」的工具行
        #expect(r.feed.messages.compactMap { message -> String? in
            guard case .tool(_, _, _, .failed(let why)) = message.kind else { return nil }
            return why
        }.isEmpty)
    }

    @Test("话先到、调用后到:不弹卡")
    func wordsBeforeCall() async {
        let model = ControlledModel([command("git push"), ControlledModel.say("好")], holding: [1])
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

    @Test("事件与系统插话不动卡;用户说话时两张卡都还在,main 的按被拒停、另起一轮读那句话")
    func othersDoNotWithdraw() async {
        let model = ControlledModel([command("git push"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git push"))
        r.main.receive(event(2, .task))
        r.main.receive(event(3, .webhook))
        r.main.receive(event(4, .schedule))
        #expect(r.main.steer(title: "MCP", text: "某个 server 掉线了"))
        #expect(r.approvals.pending.map(\.taskID) == ["main"])
        let worker = Task { await r.approvals.approver(for: "t-1").approve(reason: "干活的卡", alwaysRule: nil) }
        #expect(await waitForCard(r.approvals, "干活的卡", taskID: "t-1"))
        r.main.receive(typed(5))
        // 两张卡都还在:谁的话都不替用户答卡
        #expect(r.approvals.pending.map(\.taskID) == ["main", "t-1"])
        // main 的这一轮按被拒停;紧接着的那一轮把插队格里的第 5 句与系统插话连同排队格队首那件事件一起当开头读走
        // (读走时整个插队格一起拿、排队格只拿队首一条),后面两件事件各开一轮。等运行收尾再断言:
        // 这几次新请求在同一拍里连着发出,等「恰好第 2 次」等不到
        decide(r.approvals, .denied)
        await settle(r.main)
        decide(r.approvals, .allowed, taskID: "t-1")
        #expect(await worker.value == .allowed)
        #expect(model.requests.count > 1)
        let afterDeny = model.requests.dropFirst().map { String(describing: $0.items) }
        #expect(afterDeny.contains { $0.contains("第 5 句") })
        #expect(r.tools.executed.isEmpty)
        #expect(gateOutcomes(r.main) == ["denied"])
    }

    @Test("没读的话挪进了排队格:前面那件事件开的轮照样弹卡,不会一问就撤")
    func queuedWordsDoNotWithdraw() async {
        // 第 1 轮到步数上限(1 步),这期间到的话挪进排队格、排在事件后面
        let model = ControlledModel([ControlledModel.call("list_apps"), ControlledModel.say("到上限了"),
                                     command("git push", id: "c2"), ControlledModel.say("好")], holding: [1])
        let r = rig(model, maxSteps: 1)
        r.main.receive(typed(1))
        await model.waitForRequests(1)
        r.main.receive(event(2, .task))
        r.main.receive(typed(3))
        model.release(1)
        #expect(await waitForCard(r.approvals, "git push"))
        #expect(gateOutcomes(r.main).isEmpty)
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["list_apps", "run_script"])
    }

    @Test("卡挂着时连着来了几句话:卡不动,答完读一句,下一次调用照样弹卡")
    func wordsWaitForEachCardInTurn() async {
        let commands = ["git push a", "git push b", "git push c", "git push d"]
        let model = ControlledModel(commands.enumerated().map { command($1, id: "c\($0)") } + [ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        for (index, text) in commands.enumerated() {
            #expect(await waitForCard(r.approvals, text))
            let requestID = r.approvals.pending.first(where: { $0.taskID == "main" })?.requestID
            r.main.receive(typed(index + 2))
            // 话来了卡不动:还是这一张,答完才轮到那句话
            #expect(r.approvals.pending.count == 1 && r.approvals.pending.first?.requestID == requestID)
            decide(r.approvals, .allowed)
        }
        await settle(r.main)
        #expect(r.tools.executed == ["run_script", "run_script", "run_script", "run_script"])
        #expect(model.requests.count == 5)
    }

    @Test("前面连着两步被拦,第三步让路:让路那步不往上数,这一轮不收口")
    func withdrawalDoesNotFinishBlockedStreak() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.call("click", id: "c2"),
                                     command("git push", id: "c3"), ControlledModel.say("好")], holding: [3])
        let r = rig(model)
        _ = r.occupancy.claim(.init(id: "t-1", label: "别的任务")) // click 当场被拦
        r.main.receive(typed(1))
        await model.waitForRequests(3) // 卡在第 3 个请求上:让路的调用还没发出,话先收进插队格
        r.main.receive(typed(2))
        model.release(3)
        await settle(r.main)
        #expect(model.requests.count == 4)
        #expect(r.tools.executed.isEmpty)
    }

    /// 一条回复里发几个调用:要放行的命令在前,后面是不用放行的
    private func step(_ names: [String], id: String = "s") -> AgentCore.AssistantMessage {
        let calls = names.enumerated().map { index, name in
            ToolCall(id: "\(id)\(index)", name: name, args: name == "run_script" ? ["command": "git push"] : [:])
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

    @Test("让路之后,同一步里排在后面的调用一律不执行;下一步照常")
    func restOfStepSkippedAfterWithdrawal() async {
        let model = ControlledModel([step(["run_script", "dispatch_task", "list_apps"]),
                                     step(["list_apps"], id: "n"), ControlledModel.say("好")], holding: [1])
        let tools = Declared()
        let r = rig(model, executor: tools)
        r.main.receive(typed(1))
        await model.waitForRequests(1) // 卡在第一个请求上:话先收进插队格,调用到的时候让路、不挂卡
        r.main.receive(typed(2))
        model.release(1)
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
        #expect(await waitForCard(r.approvals, "git push"))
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
            let model = ControlledModel([command("git push"), ControlledModel.say("不会到")])
            let approvals = ending == "timeout" ? TaskCardApprover(timeout: .milliseconds(50)) : TaskCardApprover()
            let r = rig(model, approvals: approvals)
            r.main.receive(typed(1))
            if ending != "timeout" {
                #expect(await waitForCard(r.approvals, "git push"))
                if ending == "deny" { decide(r.approvals, .denied) } else { r.main.stop() }
            }
            await settle(r.main)
            #expect(r.tools.executed.isEmpty, "\(ending)")
            #expect(model.requests.count == 1, "\(ending)")
            #expect(gateOutcomes(r.main) == [ending == "stop" ? "cancelled" : "denied"], "\(ending)")
        }
    }

    @Test("语音和手机发的话同样不动卡", arguments: [ChatFeed.Source.voice, .phone])
    func spokenWordsLeaveCardAlone(source: ChatFeed.Source) async {
        let model = ControlledModel([command("git push"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git push"))
        let requestID = r.approvals.pending.first?.requestID
        r.main.receive(typed(2, source: source))
        // 卡还在,模型没有重新发请求
        #expect(r.approvals.pending.count == 1 && r.approvals.pending.first?.requestID == requestID)
        #expect(model.requests.count == 1)
        decide(r.approvals, .allowed)
        await settle(r.main)
        #expect(r.tools.executed == ["run_script"])
        let heard = model.requests.count > 1 ? String(describing: model.requests[1].items) : ""
        #expect(heard.contains("第 2 句"))
    }

    @Test("卡挂着时来了话、点了拒绝:这一轮按被拒停,另起一轮读那句话")
    func deniedThenReadsParkedWords() async {
        let model = ControlledModel([command("git push"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await waitForCard(r.approvals, "git push"))
        r.main.receive(typed(2))
        decide(r.approvals, .denied)
        #expect(await TestWaits.untilOnMain { model.requests.count == 2 })
        await settle(r.main)
        #expect(r.tools.executed.isEmpty)
        #expect(gateOutcomes(r.main) == ["denied"])
        let heard = model.requests.count > 1 ? String(describing: model.requests[1].items) : ""
        #expect(heard.contains("第 2 句"))
    }
}

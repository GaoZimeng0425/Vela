import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 问用户的卡(ADR-0063):与审批卡同一条规矩——卡挂着时来的话不动卡,点了之后同一轮接着读;
/// 话先到、调用后到的让路不挂卡。答了什么、跳过了什么如实回给模型
@MainActor
@Suite("问用户的卡", .timeLimit(.minutes(5)))
struct AskUserTests {
    private typealias Fakes = MainAgentDesktopTests

    private struct Rig {
        let main: MainAgentRunner
        let questions: QuestionCenter
    }

    private final class ShownPanel: StatusPresenting {
        var gateChoices: GateChoices?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    private func rig(_ model: ControlledModel, questions: QuestionCenter = QuestionCenter()) -> Rig {
        let ask = AskUserTool(center: questions)
        let main = MainAgentRunner(model: model, tools: ask, status: Fakes.Panel(), sessions: AgentSessions(), modelName: "m")
        ask.yields = { [weak main] in main?.hasUnreadUserWords ?? false }
        return Rig(main: main, questions: questions)
    }

    private func typed(_ n: Int, source: ChatFeed.Source = .text) -> MainAgentInput {
        .person(id: "event:\(n)", source: source, transcript: "第 \(n) 句")
    }

    private func ask(id: String = "c1") -> AgentCore.AssistantMessage {
        ControlledModel.call("ask_user", ["question": "晚饭吃什么?", "options": "面条 | 快\n饺子(推荐)\n米饭"], id: id)
    }

    private func settle(_ main: MainAgentRunner) async {
        let finished = await TestWaits.value(Task { @MainActor in await main.settle() })
        if finished == nil { main.stop() }
    }

    /// 第 n 次请求里回喂给模型的工具结果
    private func fed(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item in
            guard case .toolResult(_, _, let result) = item else { return nil }
            return result.detail
        }
    }

    @Test("卡挂着时来了话:卡不动、模型没动;点了选项,模型拿到选的标签与自己写的,同一轮接着读那句话")
    func wordsAfterCardShown() async {
        let model = ControlledModel([ask(), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await TestWaits.untilOnMain { r.questions.pending != nil })
        guard let requestID = r.questions.pending?.requestID else {
            Issue.record("问卡没挂出来")
            return
        }
        // 「(推荐)」从标签上摘掉、记成推荐项;单选的卡
        let card = r.questions.pending?.asking
        #expect(card?.options.map(\.label) == ["面条", "饺子", "米饭"] && card?.recommended == 1 && card?.multiple == false)
        r.main.receive(typed(2))
        #expect(r.questions.pending?.requestID == requestID && model.requests.count == 1)
        #expect(r.questions.answer(requestID: requestID, selected: [2], custom: " 加个蛋 "))
        await settle(r.main)
        #expect(model.requests.count == 2)
        let heard = model.requests.count > 1 ? String(describing: model.requests[1].items) : ""
        #expect(heard.contains(#"{"custom":"加个蛋","selected":["米饭"]}"#))
        #expect(heard.contains("第 2 句"))
        #expect(r.questions.pending == nil)
    }

    @Test("话先到、调用后到:不挂卡,按未执行回给模型让它先读新话;编号不对的答案不生效")
    func wordsBeforeCall() async {
        let model = ControlledModel([ask(), ControlledModel.say("好")], holding: [1])
        var shown = false
        let questions = QuestionCenter()
        let watch = questions.$pending.sink { if $0 != nil { shown = true } }
        defer { watch.cancel() }
        let r = rig(model, questions: questions)
        r.main.receive(typed(1))
        await model.waitForRequests(1)
        r.main.receive(typed(2))
        model.release(1)
        await settle(r.main)
        #expect(!shown)
        #expect(!r.questions.answer(requestID: "不认识的编号", selected: [0], custom: nil))
        #expect(model.requests.count == 2)
        let fed = model.requests.count > 1 ? fed(model.requests[1]) : []
        #expect(fed == [ToolResult.questionWithdrawn.detail])
    }

    @Test("浮窗同时出卡:在浮窗上答了,对话窗口那张再答不算;运行被停止,浮窗也收")
    func answeredOnPanel() async throws {
        let panel = ShownPanel()
        let questions = QuestionCenter(status: panel)
        let asking = QuestionCenter.Asking(question: "发给哪个张伟?", options: [.init(label: "设计"), .init(label: "财务")])
        let first = Task { @MainActor in try await questions.ask(asking) }
        #expect(await TestWaits.untilOnMain { questions.pending != nil })
        let pending = try #require(questions.pending)
        guard case .awaitingAnswer(let shown) = panel.shown.last else {
            Issue.record("浮窗没出卡")
            return
        }
        shown.answer([1], nil)
        #expect(!questions.answer(requestID: pending.requestID, selected: [0], custom: nil))
        #expect(try await first.value == .selected([1], custom: nil))
        #expect(panel.shown.last == .idle)

        let stopped = Task { @MainActor in try await questions.ask(asking) }
        #expect(await TestWaits.untilOnMain { questions.pending != nil })
        stopped.cancel()
        #expect(await TestWaits.untilOnMain { questions.pending == nil && panel.shown.last == .idle })
    }

    @Test("跳过:卡收走,模型拿到「用户跳过了」接着往下做")
    func skip() async {
        let model = ControlledModel([ControlledModel.call("ask_user", ["question": "走高速还是国道?"]), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        #expect(await TestWaits.untilOnMain { r.questions.pending != nil })
        // 自由回答的卡:没有选项
        #expect(r.questions.pending?.asking.options.isEmpty == true)
        guard let requestID = r.questions.pending?.requestID else {
            Issue.record("问卡没挂出来")
            return
        }
        #expect(r.questions.skip(requestID: requestID))
        #expect(r.questions.pending == nil)
        await settle(r.main)
        let fed = model.requests.count > 1 ? fed(model.requests[1]) : []
        #expect(fed.count == 1 && fed.first?.hasPrefix("用户跳过了这个问题") == true)
    }
}

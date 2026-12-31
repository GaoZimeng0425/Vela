import AppKit
import Testing
@testable import StatusSurface

/// 浮窗上的问卡(ADR-0070):挂到答完为止,被盖住能回来;只有点了输入行才借键盘,别的样子一出来就还
@MainActor
@Suite("浮窗上的问卡", .timeLimit(.minutes(5)))
struct QuestionPanelTests {
    private final class Answers {
        var given: [String] = []
    }

    private func card(_ answers: Answers = Answers(), multiple: Bool = true) -> QuestionCard {
        QuestionCard(id: "q1", question: "先做哪件?", options: [.init(label: "日程"), .init(label: "待办")], multiple: multiple,
                     answer: { answers.given.append("\($0)\($1 ?? "")") }, skip: { answers.given.append("跳过") })
    }

    @Test("主 Agent 的新状态与告知都不盖问卡;收音盖住它,说完卡自己回来;答完才轮到告知")
    func staysUntilAnswered() {
        let panel = StatusArbiterTests.Panel()
        let arbiter = StatusArbiter(panel: panel, errorHold: .seconds(3600))
        let (question, capture) = (arbiter.presenter(for: .question), arbiter.presenter(for: .capture))
        let asked = SessionPhase.awaitingAnswer(card())
        question.show(asked)
        arbiter.presenter(for: .mainAgent).show(.thinking(detail: "想"))
        arbiter.inform("记待办")
        #expect(panel.shown == [asked])
        capture.show(.dictating(partial: "说"))
        capture.show(.idle)
        #expect(panel.shown == [asked, .dictating(partial: "说"), asked])
        question.show(.idle)
        #expect(panel.shown.last == .notice("记待办"))
    }

    @Test("出卡不借键盘,点了输入行才借;放行卡一来立刻还,勾了的与写了一半的还在;交了只算一次、键盘还回去")
    func keyboardOnlyWhileWriting() {
        let factory = FakePanelFactory()
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, pointerPoller: FakePointerPoller())
        let answers = Answers()
        let asked = card(answers)
        var writing: [Bool] = []
        controller.onWritingChanged = { writing.append($0) }
        controller.show(.awaitingAnswer(asked))
        let panel = factory.panels[0]
        #expect(!panel.hasKeyboard && panel.ignoredMouseEvents.last == false)
        controller.model.question?.pick(1)
        #expect(!panel.hasKeyboard)

        controller.model.beginWriting()
        #expect(panel.hasKeyboard && controller.model.isWriting)
        controller.model.question?.draft.custom = " 先发邮件 "
        controller.show(.awaitingApproval(.one(reason: "执行命令?")))
        #expect(!panel.hasKeyboard && !controller.model.isWriting)

        controller.show(.awaitingAnswer(asked))
        #expect(!panel.hasKeyboard)
        controller.model.beginWriting()
        let shown = controller.model.question
        shown?.submit()
        shown?.submit()
        #expect(answers.given == ["[1]先发邮件"])
        #expect(!panel.hasKeyboard && panel.ignoredMouseEvents.last == true)
        #expect(writing == [true, false, true, false]) // 让出 Esc 与收回成对,不然打断键从此失灵
    }

    @Test("用户点了别处,键盘被拿走:输入行收起,卡还在、还能答")
    func keyboardTakenAway() {
        let factory = FakePanelFactory()
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, pointerPoller: FakePointerPoller())
        let answers = Answers()
        controller.show(.awaitingAnswer(card(answers, multiple: false)))
        controller.model.beginWriting()
        factory.panels[0].onKeyboardLost?()
        #expect(!controller.model.isWriting && controller.model.gateOpen)
        controller.model.question?.pick(0)
        #expect(answers.given == ["[0]"])
    }
}

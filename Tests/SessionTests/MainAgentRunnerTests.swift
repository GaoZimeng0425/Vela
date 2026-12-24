import AgentCore
import Foundation
import Speaker
import StatusSurface
import Testing
@testable import Session

/// 主 Agent 的长期会话与收件口(ADR-0024 4.3、4.4;ADR-0033 第 11.4 节):假模型,断言发给模型的历史、消息列表、播报。
/// 收下的输入进会话日志的收件口,读走时由循环入账;重启后没读的跟着日志接回来。
@MainActor
@Suite("MainAgentRunner", .timeLimit(.minutes(1)))
struct MainAgentRunnerTests {
    final class Panel: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
        func showHeard(_ text: String?) {}
    }

    final class Speech: SpeechSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        func speak(_ text: String) async { lock.withLock { said.append(text) } }
        func stop() {}
        var spoken: [String] { lock.withLock { said } }
    }

    private func runner(_ model: ControlledModel, feed: ChatFeed = ChatFeed(), speech: Speech = Speech(),
                        sessions: AgentSessions = AgentSessions()) -> MainAgentRunner {
        MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: speech, sessions: sessions,
                        modelName: "m", feed: feed)
    }

    private func userTexts(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
    }

    private static let typed = MainAgentInput.person(id: "event:1", source: .text, transcript: "你好")
    private static func result(_ n: Int, speaks: Bool = false) -> MainAgentInput {
        .event(id: "event:\(n)", source: .task, title: "任务 t-\(n) 完成", body: "结论:好了", speaks: speaks)
    }

    @Test("空闲时一条输入开一轮:入账带来源标签,消息列表出用户的话;打字的回应不念")
    func idleOpensTurn() async {
        let model = ControlledModel([ControlledModel.say("你好呀")])
        let feed = ChatFeed()
        let speech = Speech()
        let main = runner(model, feed: feed, speech: speech)
        main.receive(Self.typed)
        await main.settle()
        #expect(userTexts(model.requests[0]) == ["〔打字 · event:1〕\n用户说:「你好」"])
        #expect(feed.messages.map(\.kind) == [.user("你好", .text), .assistant("你好呀")])
        #expect(speech.spoken.isEmpty)
        #expect(!main.isRunning)
        #expect(model.requests[0].tools.map(\.name) == ["click", "type_text", "run_script"]) // 工具由组装根给,原样带上
        #expect(!model.requests[0].items.contains { if case .observation = $0 { true } else { false } }) // 不观察屏幕
    }

    @Test("运行中来的用户的话进插队格:不打断,下一步读到;任务结果进排队格,这一轮做完再开一轮")
    func steerAndFollowUp() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("一"), ControlledModel.say("二")],
                                    holding: [1])
        let feed = ChatFeed()
        let main = runner(model, feed: feed)
        main.receive(Self.typed)
        await model.waitForRequests(1)
        main.receive(.person(id: "event:2", source: .text, transcript: "顺便"))
        main.receive(Self.result(3))
        // 收下即上屏(ADR-0033 第 11.1 节第 3 条:任务结果的行也在收下时出),标「待处理」
        #expect(await feedSettled { feed.messages.count == 3 && feed.messages.suffix(2).allSatisfy { $0.mark == .pending } })
        model.release(1)
        await main.settle()
        #expect(model.requests.count == 3)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:2〕\n用户说:「顺便」") // 插队:下一步
        #expect(userTexts(model.requests[2]).last == "〔任务结果 · 任务 t-3 完成〕\n结论:好了") // 排队:新一轮
        #expect(feed.messages.contains { $0.kind == .eventLabel("任务 t-3 完成", .task) })
        #expect(!feed.messages.contains { $0.mark != nil })
    }

    @Test("状态浮窗执行中那一行写动作名与说明,不露工具的内部名;有描述的写描述,多行的并成一行")
    func executingLineIsReadable() async {
        let model = ControlledModel([ControlledModel.call("click", ["target": "e12"]),
                                     ControlledModel.call("run_script", ["command": "ls ~/Desktop", "description": "列出\n桌面"]),
                                     ControlledModel.say("好了")])
        let panel = Panel()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: panel, tts: Speech(), sessions: AgentSessions(),
                                   modelName: "m", feed: ChatFeed())
        main.receive(.person(id: "event:1", source: .voice, transcript: "看看桌面"))
        await main.settle()
        let labels = panel.shown.compactMap { if case .executing(let label, _) = $0 { label } else { nil } }
        #expect(labels.map { $0.drop { $0 != " " } } == [" 点击", " 终端 列出 桌面"])
        #expect(labels.first?.hasPrefix("[1] ") == true)
    }

    @Test("默认不设步数上限:60 步各不相同的调用走完,正常收尾,浮窗只写第几步")
    func noStepLimit() async throws {
        let calls = (1...60).map { ControlledModel.call("click", ["ref": "e\($0)"], id: "c\($0)") }
        let model = ControlledModel(calls + [ControlledModel.say("都点完了")])
        let panel = Panel()
        let speech = Speech()
        let tools = FakeWorkerTools()
        let main = MainAgentRunner(model: model, tools: tools, status: panel, tts: speech, sessions: AgentSessions(),
                                   modelName: "m", feed: ChatFeed())
        main.receive(.person(id: "event:1", source: .voice, transcript: "点一遍"))
        await main.settle()
        #expect(tools.executed.count == 60)
        #expect(speech.spoken == ["都点完了"])
        let labels = panel.shown.compactMap { if case .executing(let label, _) = $0 { label } else { nil } }
        #expect(labels.last?.hasPrefix("[60] ") == true)
    }

    @Test("传了步数上限:浮窗写第几步与上限")
    func limitedStepLabel() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好了")])
        let panel = Panel()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: panel, tts: Speech(), sessions: AgentSessions(),
                                   modelName: "m", feed: ChatFeed(), maxSteps: 3)
        main.receive(.person(id: "event:1", source: .voice, transcript: "点一下"))
        await main.settle()
        let labels = panel.shown.compactMap { if case .executing(let label, _) = $0 { label } else { nil } }
        #expect(labels.first?.hasPrefix("[1/3] ") == true)
    }

    @Test("系统插话(MCP 出了问题这类事实):在跑的进插队格,下一步读到;空闲时收不进")
    func systemSteer() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")], holding: [1])
        let main = runner(model)
        #expect(!main.steer(title: "MCP server「lab」", text: "没启动好,它的工具这次没挂上。")) // 空闲:没有在跑的轮
        main.receive(Self.typed)
        await model.waitForRequests(1)
        #expect(main.steer(title: "MCP server「lab」", text: "没启动好,它的工具这次没挂上。"))
        model.release(1)
        await main.settle()
        #expect(model.requests.count == 2)
        #expect(userTexts(model.requests[1]).last == "〔系统 · MCP server「lab」〕\n没启动好,它的工具这次没挂上。")
    }

    @Test("读走进账就去掉「待处理」:第一次请求还挂着、回复没落定时就不标了(开轮去标记)")
    func markDropsWhenRecorded() async {
        let model = ControlledModel([ControlledModel.say("好")], holding: [1])
        let feed = ChatFeed()
        let main = runner(model, feed: feed)
        main.receive(Self.typed)
        await model.waitForRequests(1)
        #expect(await feedSettled { feed.messages.first?.mark == nil })
        #expect(!feed.messages.contains { $0.mark != nil })
        model.release(1)
        await main.settle()
        #expect(feed.messages.map(\.kind) == [.user("你好", .text), .assistant("好")])
    }

    @Test("手动停止:这一轮停了、两格清空,没读的标「未处理」;之后来的输入照常开新运行")
    func stopClearsSlots() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("新的一轮")], holding: [1])
        let feed = ChatFeed()
        let main = runner(model, feed: feed)
        main.receive(Self.typed)
        await model.waitForRequests(1)
        main.receive(.person(id: "event:2", source: .text, transcript: "插一句"))
        main.receive(Self.result(3))
        main.stop()
        await main.settle()
        #expect(model.requests.count == 1)
        #expect(feed.messages.contains { $0.kind == .user("插一句", .text) && $0.mark == .unprocessed })
        #expect(feed.messages.contains { $0.kind == .notice("已打断") })
        main.receive(.person(id: "event:4", source: .text, transcript: "再来"))
        await main.settle()
        #expect(model.requests.count == 2)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:4〕\n用户说:「再来」")
    }

    @Test("播报按根事件来源:语音的那一轮念出来,任务结果(根不是语音)只上屏")
    func speaksByRoot() async {
        let model = ControlledModel([ControlledModel.say("语音的回答"), ControlledModel.say("结果的转述"),
                                     ControlledModel.say("语音任务的结果")])
        let speech = Speech()
        let main = runner(model, speech: speech)
        main.receive(.person(id: "event:1", source: .voice, transcript: "几点了"))
        await main.settle()
        main.receive(Self.result(2))
        await main.settle()
        main.receive(Self.result(3, speaks: true))
        await main.settle()
        #expect(speech.spoken == ["语音的回答", "语音任务的结果"])
    }

    @Test("重启:上次收下没读的输入(用户的话、Webhook、定时、任务结果)跟着会话日志接回来,标「待处理」;两类 Agent 接上后接着处理,各入账一次;hub 重投同一条只回执")
    func restartResumesUnreadInputs() async throws {
        let (first, root) = try tempSessions("main-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let crashedModel = ControlledModel([ControlledModel.call("click")], holding: [1])
        let crashed = runner(crashedModel, sessions: first)
        crashed.receive(Self.typed)
        await crashedModel.waitForRequests(1)
        let unread = [MainAgentInput.person(id: "event:2", source: .text, transcript: "没来得及读"),
                      MainAgentInput.event(id: "event:3", source: .webhook, title: "新 issue", body: "x", speaks: false),
                      MainAgentInput.event(id: "event:4", source: .schedule, title: "早报", body: "y", speaks: false),
                      Self.result(5)]
        for input in unread { #expect(crashed.receive(input)) }
        await crashed.flush()
        await abandonProcess(crashed, sessions: first)

        let reborn = try AgentSessions(root: root) { _ in }
        let second = ControlledModel([ControlledModel.say("都处理了"), ControlledModel.say("都处理了")])
        let feed = ChatFeed()
        let restarted = runner(second, feed: feed, sessions: reborn)
        let session = try #require(await reborn.latestDialogue())
        restarted.restore(session)
        #expect(!restarted.isRunning) // 两类 Agent 接上之前不开始处理
        #expect(await feedSettled { feed.messages.filter { $0.mark == .pending }.count == 4 })
        #expect(feed.messages.contains { $0.kind == .user("没来得及读", .text) })
        #expect(feed.messages.contains { $0.kind == .eventLabel("新 issue", .webhook) })
        #expect(feed.messages.contains { $0.kind == .eventLabel("早报", .schedule) })
        // hub 把上次没收下回执的那条又投了一遍:已在收件口里,只回执、不重复入队
        #expect(!restarted.receive(Self.result(5)))
        restarted.beginServing()
        await restarted.settle()
        let said = session.userTexts
        for input in unread { #expect(said.filter { $0 == input.text }.count == 1, "\(input.id)") }
        #expect(session.inboxQueues.nextTurn.isEmpty && session.inboxQueues.nextStep.isEmpty)
        #expect(!feed.messages.contains { $0.mark != nil })
    }

    @Test("重启:进程在上一步读走、入账了插话之后退出(半截轮),重启后那句不再放回收件口(放回去会入账两次)")
    func restartKeepsRecordedSteers() async throws {
        let (first, root) = try tempSessions("main-restart-steer")
        defer { try? FileManager.default.removeItem(at: root) }
        let heldModel = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好的"), ControlledModel.say("好的")],
                                        holding: [2])
        let crashed = runner(heldModel, sessions: first)
        crashed.receive(Self.typed)
        await heldModel.waitForRequests(1)
        crashed.receive(.person(id: "event:2", source: .text, transcript: "顺便"))
        heldModel.release(1)
        // 第二步读走了「顺便」并入账,请求还挂着:日志里是半截轮(没有 turn/end),重启时补成「被打断」
        await heldModel.waitForRequests(2)
        await abandonProcess(crashed, sessions: first)

        let reborn = try AgentSessions(root: root) { _ in }
        let model = ControlledModel([ControlledModel.say("不该再跑")])
        let restarted = runner(model, sessions: reborn)
        let session = try #require(await reborn.latestDialogue())
        restarted.restore(session)
        restarted.beginServing()
        await restarted.settle()
        #expect(model.requests.isEmpty)
        #expect(session.userTexts.filter { $0.contains("顺便") }.count == 1)
        #expect(session.inboxQueues.nextTurn.isEmpty && session.inboxQueues.nextStep.isEmpty)
    }
}

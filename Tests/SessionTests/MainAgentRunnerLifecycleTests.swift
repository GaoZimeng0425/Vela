import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
@testable import Session

/// 主 Agent 运行的生命周期:重新开始排进运行链、手动停止作废有记录、同一条输入只一轮、步数上限时插队格挪排队格。
/// 重启相关的场景在 `MainAgentRunnerTests.restartResumesUnreadInputs`;否定的结论不靠 sleep,靠闸门与回调。
@MainActor
@Suite("MainAgentRunner 生命周期", .timeLimit(.minutes(1)))
struct MainAgentRunnerLifecycleTests {
    private func runner(_ model: ControlledModel, feed: ChatFeed = ChatFeed(), sessions: AgentSessions = AgentSessions(),
                        maxSteps: Int = 30, tools: any ToolExecuting = FakeWorkerTools()) -> MainAgentRunner {
        MainAgentRunner(model: model, tools: tools, status: MainAgentRunnerTests.Panel(), sessions: sessions,
                        modelName: "m", feed: feed, maxSteps: maxSteps)
    }

    private static func typed(_ n: Int, _ text: String) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: text)
    }

    private static func result(_ n: Int) -> MainAgentInput {
        .event(id: "event:\(n)", source: .task, title: "任务 t-\(n) 完成", body: "结论:好了", speaks: false)
    }

    private func userTexts(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
    }

    @Test("上一次运行收尾时来的输入:开新运行,记在同一场会话里、在那里被读走")
    func notesFollowInbox() async throws {
        let model = ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")])
        let main = runner(model)
        var injected = false
        main.onRunningChanged = { running in
            guard !running, !injected else { return }
            injected = true
            main.receive(Self.typed(2, "收尾时来的")) // 上一次运行还在收尾
        }
        main.receive(Self.typed(1, "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)
        let session = try #require(main.session)
        #expect(session.userTexts == ["〔打字 · event:1〕\n用户说:「第一句」", "〔打字 · event:2〕\n用户说:「收尾时来的」"])
        #expect(session.inboxQueues.nextTurn.isEmpty && session.inboxQueues.nextStep.isEmpty)
    }

    @Test("重新开始做到一半来的输入:排在它后面、接着新的一场做,重新开始不被撤销;收下时上的那行被清屏清掉,开轮时补回")
    func startOverIsSerialized() async throws {
        let model = ControlledModel([ControlledModel.say("旧的"), ControlledModel.say("新的")])
        let feed = ChatFeed()
        let main = runner(model, feed: feed)
        main.receive(Self.typed(1, "旧话"))
        await main.settle()
        let old = try #require(main.session)
        var shownWhenReceived = false
        var claimed = false
        main.onStartOverClaimed = {
            // 重新开始已占位、排进运行链、还没做完:同一段主线程同步代码里送进输入(不靠轮询碰时机)
            claimed = main.startOverPending
            main.receive(Self.typed(2, "新话"))
        }
        #expect(await main.startOver() == .done)
        main.onStartOverClaimed = nil
        #expect(claimed)
        #expect(await feedSettled { feed.messages.last?.kind == .user("新话", .text) })
        shownWhenReceived = feed.messages.last?.mark == .pending
        #expect(shownWhenReceived)
        await main.settle()
        #expect(userTexts(model.requests[1]) == ["〔打字 · event:2〕\n用户说:「新话」"])
        // 收下时上的那一行随重新开始被清掉(ADR-0024 4.7 第 8 条):开轮时补回,只有一行、没有标记,排在提示后面
        #expect(feed.messages.first?.kind == .notice("已重新开始:旧的归档,照常保留 30 天"))
        #expect(feed.messages.filter { $0.kind == .user("新话", .text) }.count == 1)
        #expect(feed.messages.allSatisfy { $0.mark == nil })
        // 另起了一场:新的一场上只有新话与谱系记录;旧的一场原样留着
        let fresh = try #require(main.session)
        #expect(fresh !== old)
        #expect(fresh.userTexts == ["〔打字 · event:2〕\n用户说:「新话」"])
        #expect(fresh.records(.ledgerRestart).count == 1)
        #expect(old.userTexts == ["〔打字 · event:1〕\n用户说:「旧话」"])
    }

    @Test("手动停止作废的输入按 id 记下:从会话日志的收件口折回来,两格是空的")
    func discardIsRecorded() async throws {
        let model = ControlledModel([ControlledModel.call("click")], holding: [1])
        let main = runner(model)
        main.receive(Self.typed(1, "做点事"))
        await model.waitForRequests(1)
        main.receive(Self.typed(2, "插一句"))
        main.receive(Self.result(3))
        main.stop()
        await main.settle()
        let session = try #require(main.session)
        #expect(session.inboxQueues.nextTurn.isEmpty && session.inboxQueues.nextStep.isEmpty)
        #expect(session.userTexts == ["〔打字 · event:1〕\n用户说:「做点事」"])
    }

    @Test("同一条输入(同一 id)收两次只开一轮")
    func duplicateIDIgnored() async {
        let model = ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")])
        let main = runner(model)
        main.receive(Self.result(3))
        main.receive(Self.result(3))
        await main.settle()
        #expect(model.requests.count == 1)
    }

    @Test("到步数上限:先发收尾一问(ADR-0026 第 6 节),插队格里没读的挪到排队格,开新一轮读到")
    func stepLimitMovesSteer() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("已完成:点开了 还剩:收尾"),
                                     ControlledModel.say("读到了")], holding: [1])
        let feed = ChatFeed()
        let main = runner(model, feed: feed, maxSteps: 1)
        main.receive(Self.typed(1, "做一步"))
        await model.waitForRequests(1)
        main.receive(Self.typed(2, "插一句"))
        model.release(1)
        await main.settle()
        #expect(model.requests.count == 3) // 第一步 → 收尾一问 → 新一轮
        #expect(model.requests[1].tools.isEmpty) // 收尾那一问不带工具,也还没读到插话:账上只有开头那句
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:1〕\n用户说:「做一步」") // 账上只有开头那句
        #expect(userTexts(model.requests[2]).last == "〔打字 · event:2〕\n用户说:「插一句」")
        #expect(!feed.messages.contains { $0.mark != nil })
    }

    @Test("原地打转(主 Agent 自己这一轮):照到步数上限处理——收了尾念收尾,插队格里没读的挪到排队格开新一轮")
    func stuckMovesSteer() async {
        struct Refusing: ToolExecuting {
            let specs: [ToolSpec] = []
            func execute(_ call: ToolCall) async throws -> ToolResult { ToolResult(effect: .refused, detail: "未执行:拦下") }
        }
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.call("click"), ControlledModel.call("click"),
                                     ControlledModel.say("卡在:点了没反应"), ControlledModel.say("读到了")], holding: [3])
        let feed = ChatFeed()
        let main = runner(model, feed: feed, tools: Refusing())
        main.receive(Self.typed(1, "做一步"))
        await model.waitForRequests(3)
        main.receive(Self.typed(2, "插一句")) // 第 3 步的回复还没交:插话要到下一个步边界才读,而第 3 步之后就收口了
        model.release(3)
        await main.settle()
        // 连着 3 步被拦收口,发收尾一问(没读到插话);没读的插话挪到排队格,开新一轮读到
        #expect(model.requests.count == 5)
        #expect(model.requests[3].tools.isEmpty)
        #expect(userTexts(model.requests[4]).last == "〔打字 · event:2〕\n用户说:「插一句」")
        // 打字来的这一轮不念:收尾的回答作为回复上屏,消息列表照旧标「原地打转」
        #expect(feed.messages.contains { $0.kind == .assistant("卡在:点了没反应") })
        #expect(feed.messages.contains { $0.kind == .notice("原地打转,先停下了") })
    }

    @Test("一轮结束(或作废)时交出这一轮读进账的输入 id,供放掉产出句柄")
    func inputsSettled() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")], holding: [1])
        let main = runner(model)
        var settled: [[String]] = []
        main.onInputsSettled = { settled.append($0) }
        main.receive(Self.typed(1, "一"))
        await model.waitForRequests(1)
        main.receive(Self.typed(2, "二"))
        model.release(1)
        await main.settle()
        #expect(settled == [["event:1", "event:2"]])
    }

    @Test("一轮收尾时报一份(ADR-0059):这一轮的输入与它们的根、没人插话、怎么收的尾、最终回复")
    func turnEndReported() async throws {
        let model = ControlledModel([ControlledModel.say("周报写好了")])
        let main = runner(model)
        var ends: [MainTurnEnd] = []
        main.onTurnEnded = { ends.append($0) }
        let root = InputRoot(type: "schedule.weekly", seq: 7)
        main.receive(.event(id: "event:7", source: .schedule, title: "周报", body: "任务说明:写周报", speaks: false, root: root))
        await main.settle()
        #expect(ends.count == 1)
        let end = try #require(ends.first)
        #expect(end.inputs == ["event:7"])
        #expect(end.roots == [root])
        #expect(!end.answeredPerson)
        #expect(end.ending == .done && end.reason == nil)
        #expect(end.reply == "周报写好了")
    }

    @Test("轮中插队读进一句用户的话:收尾那份里记着人插了话,输入与插队的一起报;人说的话没有根")
    func turnEndSeesInterjection() async throws {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")], holding: [1])
        let main = runner(model)
        var ends: [MainTurnEnd] = []
        main.onTurnEnded = { ends.append($0) }
        let root = InputRoot(type: "schedule.weekly", seq: 7)
        main.receive(.event(id: "event:7", source: .schedule, title: "周报", body: "写周报", speaks: false, root: root))
        await model.waitForRequests(1)
        main.receive(Self.typed(2, "等等"))
        model.release(1)
        await main.settle()
        let end = try #require(ends.first)
        #expect(end.inputs == ["event:7", "event:2"])
        #expect(end.roots == [root])
        #expect(end.answeredPerson)
    }

    @Test("收件口里有、却没登记的输入:认不出标签的按资料,不当成用户的话")
    func fallbackIsData() {
        let unknown = MainAgentRunner.fallbackInput(userMessage(id: "x", text: "随便一段文字"))
        #expect(!unknown.source.isPerson)
        let person = MainAgentRunner.fallbackInput(userMessage(id: "y", text: EventInputLabel.render(
            source: .voice, title: "y", body: "用户说:「你好」")))
        #expect(person.source == .voice)
        #expect(person.display == "你好")
        // 人的标签、正文里取不出原话:同样按资料,不算用户的话(记笔记只认原话)
        let garbled = MainAgentRunner.fallbackInput(userMessage(id: "z", text: EventInputLabel.render(
            source: .text, title: "z", body: "不是「用户说」的写法")))
        #expect(!garbled.source.isPerson)
        #expect(garbled.display == "资料(来源不明)")
    }

    @Test("最后一轮做完、这次运行还没退出时来的输入:开新运行读到")
    func closedInboxRefusesLateInput() async {
        let model = ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")])
        let main = runner(model)
        var injected = false
        main.afterLastTurn = {
            guard !injected else { return }
            injected = true
            main.receive(Self.typed(2, "关口上来的")) // 这次运行还没退出(active 仍是它)
        }
        main.receive(Self.typed(1, "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:2〕\n用户说:「关口上来的」")
    }

    @Test("回复落定之后才到的插话:没有步边界会读到它,这一轮照常收尾,插话挪到排队格开新一轮")
    func steerAfterReplyIsQueued() async {
        let model = ControlledModel([ControlledModel.say("第一轮"), ControlledModel.say("第二轮")])
        let main = runner(model)
        var injected = false
        main.afterLastTurn = {
            guard !injected else { return }
            injected = true
            main.receive(Self.typed(2, "收尾时插的")) // 人说的话进插队格,可这时已经没有下一步了
        }
        main.receive(Self.typed(1, "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:2〕\n用户说:「收尾时插的」")
    }

    @Test("Esc 占用跟着「这一轮在回应用户的话」:任务结果开的转述轮不占;转述中插进用户的话就占")
    func answeringPerson() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好"),
                                     ControlledModel.say("转述"), ControlledModel.say("答")], holding: [1])
        let main = runner(model)
        var changes: [Bool] = []
        main.onAnsweringPersonChanged = { changes.append($0) }
        main.receive(Self.typed(1, "做点事"))
        await model.waitForRequests(1)
        #expect(main.isAnsweringPerson)
        model.release(1)
        await main.settle()
        #expect(!main.isAnsweringPerson)
        #expect(changes == [true, false])
        // 任务结果开的一轮:不占
        main.receive(Self.result(3))
        await main.settle()
        #expect(model.requests.count == 3)
        #expect(changes == [true, false])
        main.receive(Self.typed(4, "再问一句"))
        await main.settle()
        #expect(changes == [true, false, true, false])
    }

    @Test("转述任务结果的一轮里读到插队的用户的话:从那一步起算在回应用户")
    func steerMakesAnswering() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")], holding: [1])
        let main = runner(model)
        var changes: [Bool] = []
        main.onAnsweringPersonChanged = { changes.append($0) }
        main.receive(Self.result(1))
        await model.waitForRequests(1)
        #expect(!main.isAnsweringPerson)
        main.receive(Self.typed(2, "插一句"))
        model.release(1)
        await main.settle()
        #expect(changes == [true, false])
    }

    @Test("收下用户的话那一刻就占 Esc:转述轮里插进来、还没读到也算;作废后放开")
    func answeringFromAcceptance() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")], holding: [1])
        let main = runner(model)
        main.receive(Self.result(1))
        await model.waitForRequests(1)
        #expect(!main.isAnsweringPerson)
        main.receive(Self.typed(2, "插一句"))
        #expect(main.isAnsweringPerson) // 同步:收下即占,不等循环读到
        main.stop()
        model.release(1)
        await main.settle()
        #expect(!main.isAnsweringPerson)
    }

    @Test("空闲时来的用户的话:开新运行那一刻就占(运行还排在运行链上)")
    func answeringFromStart() {
        let main = runner(ControlledModel([ControlledModel.say("好")]))
        main.receive(Self.typed(1, "做点事"))
        #expect(main.isAnsweringPerson)
    }

    @Test("停止之后:开过几次运行照常计数(看门狗据此判断还在跑的是不是同一次)")
    func runCount() async {
        let main = runner(ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")]))
        main.receive(Self.typed(1, "一"))
        await main.settle()
        main.receive(Self.typed(2, "二"))
        await main.settle()
        #expect(main.startedRunCount == 2)
    }

    @Test("没进主 Agent 就被丢弃的用户的话:原话上屏标「未处理」,写着当时的时刻")
    func discardedShown() {
        let feed = ChatFeed()
        let main = runner(ControlledModel([]), feed: feed)
        main.showUnprocessed(.person(id: "event:1", source: .voice, transcript: "上次说的"), recordedAt: 1_798_093_920)
        #expect(feed.messages.map(\.kind) == [.user("上次说的", .voice)])
        #expect(feed.messages.first?.mark == .unprocessed)
        #expect(feed.messages.first?.time == Date(timeIntervalSince1970: 1_798_093_920))
    }

    @Test("开轮之前就被停止:收下时已上屏的那句留着、标「未处理」(它没被处理),不再问模型")
    func stoppedBeforeOpening() async {
        let feed = ChatFeed()
        let model = ControlledModel([ControlledModel.say("不该到这")])
        let main = runner(model, feed: feed)
        main.receive(Self.typed(1, "A"))
        main.stop() // 同一段同步代码里:这次运行排在运行链上,还没开始
        await main.settle()
        #expect(model.requests.isEmpty)
        #expect(await feedSettled { feed.messages.first?.mark == .unprocessed })
        #expect(feed.messages.map(\.kind) == [.user("A", .text)])
        #expect(!feed.isRunning)
    }

    @Test("收过的 id 按序号修剪:只留最近一段,很早的会被忘掉")
    func receivedIDsPruned() {
        let main = runner(ControlledModel([]))
        let limit = MainAgentRunner.receivedIDLimit
        for n in 1...(limit * 2 + 1) { #expect(main.remember("event:\(n)")) }
        #expect(!main.remember("event:\(limit * 2 + 1)")) // 最近的仍认得
        #expect(main.remember("event:1")) // 很早的已修剪掉
    }

    @Test("同一 id 第二次收:返回 false;第一次返回 true")
    func receiveReturnsOnce() async {
        let main = runner(ControlledModel([ControlledModel.say("好")]))
        #expect(main.receive(Self.typed(1, "一")))
        #expect(!main.receive(Self.typed(1, "一")))
        await main.settle()
    }

    @Test("摘要连着失败、一次跨过阈值(同一步里落两次失败):到了阈值就提示一次,之后不重复")
    func failureNoticeWhenCountJumpsPastThreshold() throws {
        var script = try ChatScript()
        for n in 1...4 {
            try script.put(.compactionStart(CompactionStartData(compactionId: "c\(n)", turn: nil)))
            try script.put(.compactionEnd(CompactionEndData(compactionId: "c\(n)", turn: nil,
                                                            error: "摘要失败")))
        }
        let feed = ChatFeed()
        let main = runner(ControlledModel([]), feed: feed)
        func notices() -> Int {
            feed.messages.filter { if case .notice(let text) = $0.kind { return text.contains("没能整理成检查点") } else { return false } }.count
        }
        let events = script.session.snapshotEvents()
        main.noteCompactionFailures(in: events)
        #expect(notices() == 1)
        main.noteCompactionFailures(in: events)
        #expect(notices() == 1)
    }
}

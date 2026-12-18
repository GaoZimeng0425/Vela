import Foundation
import Testing
import TestWaits
import AgentCore
import StatusSurface
@testable import Session

/// 主 Agent 运行的生命周期(第 6 步 6d1 复审):旁注跟着收件口走、开场旁注先落盘、重新开始排进运行链、
/// 手动停止作废有记录、同一条输入只一轮、步数上限时插队格挪排队格。
/// 崩溃用「新建运行器读同一份记录、旧运行器不再写」模拟;否定的结论不靠 sleep,靠闸门与回调。
@MainActor
@Suite("MainAgentRunner 生命周期", .timeLimit(.minutes(1)))
struct MainAgentRunnerLifecycleTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vela-main-life-\(UUID().uuidString)")
    }

    private func runner(_ model: ControlledModel, feed: ChatFeed = ChatFeed(), journal: SessionJournal? = nil,
                        maxSteps: Int = 30, restoring: Task<RestoredLedger?, Never>? = nil,
                        tools: any ToolExecuting = FakeWorkerTools()) -> MainAgentRunner {
        MainAgentRunner(model: model, tools: tools, status: MainAgentRunnerTests.Panel(), journal: journal,
                        modelName: "m", feed: feed, maxSteps: maxSteps, restoring: restoring)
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

    /// 目录里每个记录文件的解析结果
    private func sessions(_ dir: URL) -> [SessionJournal.ParsedSession] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        return files.compactMap { name in
            let lines = (try? SessionJournal.readLines(dir.appendingPathComponent(name))) ?? []
            return SessionJournal.parse(lines, id: String(name.dropLast(".jsonl".count)))
        }
    }

    /// 一个永远不放的拼账(旧运行器卡在装账上,不再往下写)
    private func stuckRestore() -> Task<RestoredLedger?, Never> {
        Task {
            // 一个永不发值的流:任务被取消时迭代结束(不轮询)
            let (never, continuation) = AsyncStream<Void>.makeStream()
            for await _ in never {}
            withExtendedLifetime(continuation) {}
            return nil
        }
    }

    @Test("空闲时来的输入:收下就落旁注;开场条目入账前退出,重启时它算没读(事件等重投、人话标未处理)")
    func openingNoteBeforeLedger() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        let earlier = runner(ControlledModel([ControlledModel.say("好")]), journal: journal)
        earlier.receive(Self.typed(1, "先说一句"))
        await earlier.settle()

        let stuck = stuckRestore()
        let crashed = runner(ControlledModel([ControlledModel.say("不该到这")]), journal: journal, restoring: stuck)
        let notes = [crashed.receive(Self.result(5)),  // 空闲:开新运行,卡在装账上
                     crashed.receive(Self.typed(6, "也没来得及"))]  // 进同一次运行的格
        for note in notes.compactMap({ $0 }) { _ = await TestWaits.finished(note) }  // 等旁注落盘;实现退化时当场报红,而不是挂死
        #expect(notesWritten(in: dir, ids: ["event:5", "event:6"]))

        let feed = ChatFeed()
        let restarted = runner(ControlledModel([]), feed: feed, journal: journal)
        #expect(restarted.unreadEventIDs == ["event:5"])
        #expect(feed.messages.contains { $0.kind == .user("也没来得及", .text) && $0.mark == .unprocessed })
        #expect(restarted.lastLog?.items.count == 2)  // 账还是上一次的
        stuck.cancel()
        crashed.stop()
        await crashed.settle()
    }

    @Test("上一次运行收尾时来的输入:开新运行,旁注记在新运行自己的文件里、在那里被读走")
    func notesFollowInbox() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")])
        let main = runner(model, journal: SessionJournal(directory: dir))
        var injected = false
        main.onRunningChanged = { running in
            guard !running, !injected else { return }
            injected = true
            main.receive(Self.typed(2, "收尾时来的"))  // 上一次运行还在写收尾行
        }
        main.receive(Self.typed(1, "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)
        let parsed = sessions(dir)
        let second = try #require(parsed.first { $0.notes.contains { $0.id == "event:2" } })
        #expect(second.readInputIDs.contains("event:2"))
        #expect(!second.notes.contains { $0.id == "event:1" })
        let first = try #require(parsed.first { $0.readInputIDs.contains("event:1") })
        #expect(first.id != second.id)
        #expect(!first.notes.contains { $0.id == "event:2" })
    }

    @Test("重新开始做到一半来的输入:排在它后面、接着新账做,重新开始不被撤销;收下时上的那行被清屏清掉,开轮时补回")
    func startOverIsSerialized() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        let model = ControlledModel([ControlledModel.say("旧的"), ControlledModel.say("新的")])
        let feed = ChatFeed()
        let main = runner(model, feed: feed, journal: journal)
        main.receive(Self.typed(1, "旧话"))
        await main.settle()
        var shownWhenReceived = false
        var claimed = false
        main.onStartOverClaimed = {
            // 重新开始已占位、排进运行链、还没做完:同一段主线程同步代码里送进输入(不靠轮询碰时机)
            claimed = main.startOverPending
            main.receive(Self.typed(2, "新话"))
            shownWhenReceived = feed.messages.last?.kind == .user("新话", .text) && feed.messages.last?.mark == .pending
        }
        #expect(await main.startOver() == .done)
        main.onStartOverClaimed = nil
        #expect(claimed)
        #expect(shownWhenReceived)
        await main.settle()
        #expect(userTexts(model.requests[1]) == ["〔打字 · event:2〕\n用户说:「新话」"])
        // 收下时上的那一行随重新开始被清掉(ADR-0024 4.7 第 8 条):开轮时补回,只有一行、没有标记,排在提示后面
        #expect(feed.messages.first?.kind == .notice("已重新开始:旧的归档,照常保留 30 天"))
        #expect(feed.messages.filter { $0.kind == .user("新话", .text) }.count == 1)
        #expect(feed.messages.allSatisfy { $0.mark == nil })
        let again = runner(ControlledModel([]), journal: journal)
        #expect(again.lastLog?.items.map { if case .user(let t) = $0 { t } else { "" } }.first == "〔打字 · event:2〕\n用户说:「新话」")
    }

    @Test("手动停止作废的输入按 id 记下:重启后不算没读")
    func discardIsRecorded() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        let model = ControlledModel([ControlledModel.call("click")], holding: [1])
        let main = runner(model, journal: journal)
        main.receive(Self.typed(1, "做点事"))
        await model.waitForRequests(1)
        main.receive(Self.typed(2, "插一句"))
        main.receive(Self.result(3))
        main.stop()
        await main.settle()
        let restarted = runner(ControlledModel([]), journal: journal)
        #expect(restarted.unreadEventIDs.isEmpty)
        #expect(try #require(journal.restoreLedger()).unreadInputs.isEmpty)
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
        #expect(model.requests.count == 3)  // 第一步 → 收尾一问 → 新一轮
        #expect(model.requests[1].tools.isEmpty)  // 收尾那一问不带工具,也还没读到插话:账上只有开头那句
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:1〕\n用户说:「做一步」")  // 账上只有开头那句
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
        main.receive(Self.typed(2, "插一句"))  // 第 3 步的回复还没交:插话要到下一个步边界才读,而第 3 步之后就收口了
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

    @Test("收件口里有、却没登记的输入:认不出标签的按资料,不当成用户的话")
    func fallbackIsData() {
        let unknown = MainAgentRunner.fallbackInput(InboxMessage(id: "x", text: "随便一段文字"))
        #expect(!unknown.source.isPerson)
        let person = MainAgentRunner.fallbackInput(InboxMessage(id: "y", text: EventInputLabel.render(
            source: .voice, title: "y", body: "用户说:「你好」")))
        #expect(person.source == .voice)
        #expect(person.display == "你好")
        // 人的标签、正文里取不出原话:同样按资料,不算用户的话(记笔记只认原话)
        let garbled = MainAgentRunner.fallbackInput(InboxMessage(id: "z", text: EventInputLabel.render(
            source: .text, title: "z", body: "不是「用户说」的写法")))
        #expect(!garbled.source.isPerson)
        #expect(garbled.display == "资料(来源不明)")
    }

    @Test("最后一轮做完、收件口关上后来的输入:不落进关上的收件口,开新运行读到")
    func closedInboxRefusesLateInput() async {
        let model = ControlledModel([ControlledModel.say("一"), ControlledModel.say("二")])
        let main = runner(model)
        var injected = false
        main.afterLastTurn = {
            guard !injected else { return }
            injected = true
            main.receive(Self.typed(2, "关口上来的"))  // 这次运行还没退出(active 仍是它)
        }
        main.receive(Self.typed(1, "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:2〕\n用户说:「关口上来的」")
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
        #expect(main.isAnsweringPerson)  // 同步:收下即占,不等循环读到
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

    @Test("没进主 Agent 就被丢弃的用户的话:原话上屏标「未处理」")
    func discardedShown() {
        let feed = ChatFeed()
        let main = runner(ControlledModel([]), feed: feed)
        main.showDiscarded(.person(id: "event:1", source: .voice, transcript: "上次说的"))
        #expect(feed.messages.map(\.kind) == [.user("上次说的", .voice)])
        #expect(feed.messages.first?.mark == .unprocessed)
    }

    @Test("装账卡住时 A → 停止 → B:收件口当场关上,B 不被作废、开新一轮")
    func stopClosesInboxAtOnce() async throws {
        let gate = TestGate()
        let model = ControlledModel([ControlledModel.say("答 B")])
        let main = runner(model, restoring: Task { await gate.wait(); return nil })
        main.receive(Self.typed(1, "A"))
        main.stop()
        main.receive(Self.typed(2, "B"))
        await gate.open()
        await main.settle()
        #expect(model.requests.count == 1)
        let request = try #require(model.requests.first)
        #expect(userTexts(request).last == "〔打字 · event:2〕\n用户说:「B」")
    }

    @Test("收下即上屏:开轮被挡住时,用户的话已经在屏上标「待处理」;开轮后不重复、标记去掉")
    func openingShownWhenReceived() async throws {
        let gate = TestGate()
        let feed = ChatFeed()
        let model = ControlledModel([ControlledModel.say("好")])
        let main = runner(model, feed: feed, restoring: Task { await gate.wait(); return nil })
        main.receive(Self.typed(1, "在吗"))
        #expect(feed.messages.map(\.kind) == [.user("在吗", .text)])
        #expect(feed.messages.map(\.mark) == [.pending])
        await gate.open()
        await main.settle()
        #expect(feed.messages.first?.kind == .user("在吗", .text))
        #expect(feed.messages.filter { $0.kind == .user("在吗", .text) }.count == 1)
        #expect(feed.messages.first?.mark == nil)
        #expect(!feed.isRunning)
    }

    @Test("开轮前被停止:收下时已上屏的那句留着,开轮后当场「已打断」收尾,不标「未处理」")
    func stoppedBeforeOpening() async throws {
        let gate = TestGate()
        let feed = ChatFeed()
        let model = ControlledModel([ControlledModel.say("不该到这")])
        let main = runner(model, feed: feed, restoring: Task { await gate.wait(); return nil })
        main.receive(Self.typed(1, "A"))
        main.stop()
        await gate.open()
        await main.settle()
        #expect(model.requests.isEmpty)
        #expect(feed.messages.map(\.kind) == [.user("A", .text), .notice("已打断")])
        #expect(feed.messages.map(\.mark) == [nil, nil])
        #expect(!feed.isRunning)
    }

    @Test("重启:没读的 Webhook、定时标「未处理」不重投;只有任务结果等 hub 重投转述")
    func restartOnlyTaskResultsReplay() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        let model = ControlledModel([ControlledModel.call("click")], holding: [1])
        let crashed = runner(model, journal: journal)
        crashed.receive(Self.typed(1, "做点事"))
        await model.waitForRequests(1)
        let notes = [crashed.receive(.event(id: "event:2", source: .webhook, title: "新 issue", body: "x", speaks: false)),
                     crashed.receive(.event(id: "event:3", source: .schedule, title: "早报", body: "y", speaks: false)),
                     crashed.receive(Self.result(4))]
        for note in notes.compactMap({ $0 }) { _ = await TestWaits.finished(note) }  // 等旁注落盘;实现退化时当场报红,而不是挂死
        #expect(notesWritten(in: dir, ids: ["event:2", "event:3", "event:4"]))

        let feed = ChatFeed()
        let restarted = runner(ControlledModel([]), feed: feed, journal: journal)
        #expect(restarted.unreadEventIDs == ["event:4"])
        #expect(feed.messages.contains { $0.kind == .eventLabel("新 issue", .webhook) && $0.mark == .unprocessed })
        #expect(feed.messages.contains { $0.kind == .eventLabel("早报", .schedule) && $0.mark == .unprocessed })
        crashed.stop()
        model.release(1)
        await crashed.settle()
    }

    @Test("收过的 id 按序号修剪:只留最近一段,很早的会被忘掉")
    func receivedIDsPruned() {
        let main = runner(ControlledModel([]))
        let limit = MainAgentRunner.receivedIDLimit
        for n in 1...(limit * 2 + 1) { #expect(main.remember("event:\(n)")) }
        #expect(!main.remember("event:\(limit * 2 + 1)"))  // 最近的仍认得
        #expect(main.remember("event:1"))  // 很早的已修剪掉
    }

    @Test("同一 id 第二次收:返回 nil;第一次返回旁注的写盘任务")
    func receiveReturnsNoteTask() async {
        let main = runner(ControlledModel([ControlledModel.say("好")]))
        #expect(main.receive(Self.typed(1, "一")) != nil)
        #expect(main.receive(Self.typed(1, "一")) == nil)
        await main.settle()
    }
}

import Foundation
import Testing
import TestWaits
import AgentCore
import Speaker
import StatusSurface
@testable import Session

/// 主 Agent 的长期会话与收件口(ADR-0024 4.3、4.4):假模型,断言账、消息列表、播报。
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
                        journal: SessionJournal? = nil) -> MainAgentRunner {
        MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: speech, journal: journal,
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
        #expect(model.requests[0].tools.map(\.name) == ["click", "type_text", "run_script"])  // 工具由组装根给,原样带上
        #expect(!model.requests[0].items.contains { if case .observation = $0 { true } else { false } })  // 不观察屏幕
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
        #expect(feed.messages.last?.mark == .pending)
        model.release(1)
        await main.settle()
        #expect(model.requests.count == 3)
        #expect(userTexts(model.requests[1]).last == "〔打字 · event:2〕\n用户说:「顺便」")  // 插队:下一步
        #expect(userTexts(model.requests[2]).last == "〔任务结果 · 任务 t-3 完成〕\n结论:好了")  // 排队:新一轮
        #expect(feed.messages.contains { $0.kind == .eventLabel("任务 t-3 完成", .task) })
        #expect(!feed.messages.contains { $0.mark != nil })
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

    @Test("重启:上次没读的任务结果记下、等 hub 重投时转述一轮(同一条只一轮);没读的用户的话标「未处理」、不自动跑")
    func restoreResumesResults() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-main-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        let first = ControlledModel([ControlledModel.call("click")], holding: [1])
        let crashed = runner(first, journal: journal)
        crashed.receive(Self.typed)
        await first.waitForRequests(1)
        let notes = [crashed.receive(.person(id: "event:2", source: .text, transcript: "没来得及读")),
                     crashed.receive(Self.result(3))]
        for note in notes.compactMap({ $0 }) { _ = await TestWaits.finished(note) }  // 等旁注落盘;实现退化时当场报红,而不是挂死
        #expect(notesWritten(in: dir, ids: ["event:2", "event:3"]))

        let second = ControlledModel([ControlledModel.say("t-3 好了")])
        let feed = ChatFeed()
        let restarted = runner(second, feed: feed, journal: journal)
        #expect(restarted.unreadEventIDs == ["event:3"])
        #expect(!restarted.isRunning)  // 不从记录里读回来跑
        #expect(feed.messages.contains { $0.kind == .user("没来得及读", .text) && $0.mark == .unprocessed })
        // hub 重投:认出是上次没转述的,转述一轮;再投一次(读回 + 重投)也只一轮
        #expect(restarted.claimUnreadEvent("event:3"))
        restarted.receive(Self.result(3))
        restarted.receive(Self.result(3))
        await restarted.settle()
        #expect(second.requests.count == 1)
        #expect(userTexts(second.requests[0]).last == "〔任务结果 · 任务 t-3 完成〕\n结论:好了")
        crashed.stop()
        first.release(1)
        await crashed.settle()
    }
}

/// 会话记录里有没有这些 id 的旁注。落盘是排队写的:调用前先等 `receive` 交回的写盘任务
func notesWritten(in dir: URL, ids: Set<String>) -> Bool {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    let noted = files.filter { $0.hasSuffix(".jsonl") }.flatMap { name -> [String] in
        let lines = (try? SessionJournal.readLines(dir.appendingPathComponent(name))) ?? []
        return lines.compactMap { if case .inboxNote(let note) = $0.entry { note.id } else { nil } }
    }
    return ids.isSubset(of: Set(noted))
}

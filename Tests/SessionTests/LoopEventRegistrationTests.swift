import Foundation
import Testing
import AgentCore
@testable import Session

/// 两个运行器往事件实例上注册(ADR-0028 第 1 节第 6 条、第 4 节「落盘要先于界面」)。
@MainActor
@Suite("运行器接事件实例", .timeLimit(.minutes(1)))
struct LoopEventRegistrationTests {
    /// 带锁的记事本(@Sendable 闭包里写)
    final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func note(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    private static func tail(_ text: String) -> any RuntimeContextProviding {
        struct Fixed: RuntimeContextProviding {
            let text: String
            func render() async -> String { text }
        }
        return Fixed(text: text)
    }

    @Test("主 Agent 的事件实例长住:跨轮不重建;留状态的挂钩靠「运行开始」归零")
    func mainEventsLiveAcrossTurns() async throws {
        let model = LedgerScriptedModel([AssistantMessage(text: "一"), AssistantMessage(text: "二")])
        let main = makeMainRunner(model, journal: nil)
        let events = main.events
        await main.run(typed: "第一句")
        await main.run(typed: "第二句")
        #expect(main.events === events)
    }

    @Test("主 Agent:会话记录最先注册——七种播报上都排第一;运行器自己接的六种排第二;状态块、记忆目录、空转识别挂在步边界上")
    func mainJournalRegistersFirst() async throws {
        let main = MainAgentRunner(model: LedgerScriptedModel([]), tools: LedgerQuickTools(), status: LedgerSilentPanel(),
                                   feed: ChatFeed(), context: Self.tail("状态"), memoryCatalog: Self.tail("目录"))
        for names in [main.events.hookNames(for: Appended.self), main.events.hookNames(for: Thinking.self),
                      main.events.hookNames(for: TextDelta.self), main.events.hookNames(for: Executing.self),
                      main.events.hookNames(for: InputRead.self), main.events.hookNames(for: RequestAppended.self)] {
            #expect(names.first == "会话记录")
        }
        for names in [main.events.hookNames(for: Thinking.self),
                      main.events.hookNames(for: TextDelta.self), main.events.hookNames(for: Executing.self),
                      main.events.hookNames(for: InputRead.self)] {
            #expect(names == ["会话记录", "主 Agent 运行器"])
        }
        // 入账播报上,重试策略也接(它要在重试后的回复入账时把浮窗交回);仍排在会话记录与运行器之后
        #expect(main.events.hookNames(for: Appended.self) == ["会话记录", "主 Agent 运行器", "重试策略"])
        // 请求配置入账只有会话记录接;检查点排在会话记录与压缩结束的记录之后(取段 id 时换段已经发生)
        #expect(main.events.hookNames(for: RequestAppended.self) == ["会话记录"])
        #expect(main.events.hookNames(for: CompactionAppended.self) == ["会话记录", "主 Agent 运行器", "主 Agent 运行器"])
        #expect(main.events.hookNames(for: StepBoundary.self) == ["状态块", "记忆目录", "空转识别"])
        // 开头输入入账时落旁注行:运行器排在空转识别之前
        #expect(main.events.hookNames(for: InputDidArrive.self) == ["主 Agent 运行器", "空转识别"])
        #expect(main.events.hookNames(for: ToolFinished.self).isEmpty)
    }

    @Test("主 Agent:一条回复入账,会话记录已落盘、消息列表已上屏——晚注册的挂钩看到它时两样都已完成")
    func journalAndFeedBeforeLaterHooks() async throws {
        let journal = tempLedgerJournal("journal-first")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([
            AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            AssistantMessage(text: "办好了"),
        ])
        let main = makeMainRunner(model, journal: journal, feed: feed)
        let notes = Notes()
        main.events.on("事后看") { [notes, journal, feed] (event: Appended) in
            guard case .assistant(let message) = event.entry.item else { return }
            // 记录端等写完才返回,所以此刻文件里该有这一行
            let files = (try? FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil)) ?? []
            let onDisk = files.contains { (try? String(contentsOf: $0, encoding: .utf8))?.contains(message.calls.first?.name ?? message.text) == true }
            let shown = await MainActor.run {
                feed.messages.contains { if case .tool = $0.kind { true } else { false } }
                    || feed.messages.contains { if case .assistant(let text) = $0.kind { text == message.text } else { false } }
            }
            notes.note("盘上:\(onDisk) 列表:\(shown)")
        }
        await main.run(typed: "第一句")
        #expect(notes.all == ["盘上:true 列表:true", "盘上:true 列表:true"])
    }

    @Test("干活 Agent:会话记录最先,然后是运行器自己(报进度、数捂话),再是尾部与空转识别——与主 Agent 同一个顺序;进度与读到的条数经实例报上来")
    func workerRegistration() async throws {
        let journal = tempLedgerJournal("worker-events")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let tape = journal.makeTape()
        let recorder = AgentRecorder(tape: tape, model: nil, started: .now)
        let runner = WorkerAgentRunner(profile: .desktop, model: ControlledModel([]), tools: FakeWorkerTools(),
                                       sensors: BlankScreenSensor(), approvals: TaskCardApprover(), permissions: PermissionState(),
                                       frontmostBundleID: { nil }, landing: { $0 }, context: ContextState())
        let progress = WorkerAgentRunnerTests.ProgressLog()
        let (events, counter) = runner.makeEvents(recorder: recorder) { progress.all.append($0) }
        #expect(events.hookNames(for: Appended.self).first == "会话记录")
        #expect(events.hookNames(for: StepBoundary.self) == ["状态块", "空转识别"])
        #expect(events.hookNames(for: InputRead.self) == ["会话记录", "干活 Agent 运行器"])
        #expect(events.hookNames(for: ToolFinished.self) == ["干活 Agent 运行器"])
        try await events.emit(ToolFinished(call: ToolCall(id: "c1", name: "click"), result: .success("click 完成")))
        try await events.emit(InputRead(InboxMessage(id: "event:9", text: "捎话"), seq: 3))
        #expect(progress.all == [.step(tool: "click", note: "click 完成", callID: "c1")])
        #expect(counter.read == 1)
        // 读进的那条:会话记录落了一行带事件 id 的条目
        await recorder.flush()
        let lines = try SessionJournal.readLines(journal.fileURL(for: tape.id))
        #expect(lines.contains { line in
            guard case .item(let record) = line.entry else { return false }
            return record.inboxId == "event:9" && record.ledgerSeq == 3
        })
    }

    @Test("一轮开头的几条输入:账序号认循环报的——挂钩在前一条后面追加条目,条目行与出处仍指向它自己")
    func openingSeqsComeFromTheLoop() async throws {
        let journal = tempLedgerJournal("opening-seqs")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let model = ControlledModel([ControlledModel.say("好"), ControlledModel.say("都收到了")])
        let main = makeMainRunner(model, journal: journal)
        main.events.on("跟着说") { (event: InputDidArrive) -> AddedEntries in
            event.opening ? AddedEntries(["跟着 \(event.id ?? "")"]) : .noOpinion
        }
        // 第一轮收尾的那一刻到了两句话:收件口还开着,进插队格;下一轮一起开头
        main.events.on("赶在收尾") { [weak main] (_: RunDidEnd) -> Void in
            guard let main else { return }
            _ = await MainActor.run { () -> [Task<Void, Never>?] in
                [main.receive(.person(id: "event:2", source: .text, transcript: "第二句")),
                 main.receive(.person(id: "event:3", source: .text, transcript: "第三句"))]
            }
        }
        main.receive(.person(id: "event:1", source: .text, transcript: "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)

        // 账上:第二轮开头的两句各隔一条「跟着」
        let ledger = try #require(main.lastLog)
        func seq(of ending: String) throws -> Int {
            try #require(ledger.entries.first { entry in
                guard case .user(let text) = entry.item else { return false }
                return text.hasSuffix(ending)
            }?.seq)
        }
        let second = try seq(of: "「第二句」")
        let third = try seq(of: "「第三句」")
        #expect(try seq(of: "跟着 event:2") == second + 1)
        #expect(third - second == 2)

        // 会话记录:条目行的账序号逐条对得上账上那一条
        let files = (try? FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil)) ?? []
        let lines = try files.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .flatMap { try SessionJournal.readLines($0) }
        let noted = lines.compactMap { line -> (String, String, Int)? in
            guard case .item(let record) = line.entry, let id = record.inboxId, let seq = record.ledgerSeq,
                  case .user(let text) = record.item else { return nil }
            return (id, text, seq)
        }
        #expect(noted.map(\.0) == ["event:1", "event:2", "event:3"])
        #expect(noted.map(\.2).suffix(2) == [second, third])
        for (_, text, seq) in noted {
            #expect(ledger.entries.first { $0.seq == seq }?.item == .user(text))
        }
        // 这一轮用户的话(记笔记核出处用):两句各是自己的序号
        #expect(main.turnUserInputs.map(\.ledgerSeq) == [second, third])
        #expect(main.turnUserInputs.map(\.inputID) == ["event:2", "event:3"])
    }

    @Test("挂钩追加的条目带着「哪个挂钩加的」落盘,读回时还在;早先的记录没有这个字段照样读回")
    func hookMarkJournaled() async throws {
        let journal = tempLedgerJournal("hook-mark")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let tape = await journal.open(.init(kind: .agent, model: "glm"))
        let recorder = AgentRecorder(tape: tape, model: "glm", started: .now)
        await recorder.observe(appendedEvent(.user("用户说:「看日志」"), seq: 1))
        await recorder.observe(Appended(entry: LedgerEntry(seq: 2, kind: .item(.user("跟着说的"), .append), hook: "跟着说")))
        await recorder.observe(CompactionAppended(entry:
            LedgerEntry(seq: 3, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1)), hook: "压缩口")))
        await recorder.end(.done)
        let text = try String(contentsOf: journal.fileURL(for: tape.id), encoding: .utf8)
        #expect(text.components(separatedBy: "\"hook\":\"跟着说\"").count == 2)
        #expect(text.components(separatedBy: "\"hook\"").count == 3)  // 只有两行带
        let restored = try #require(journal.restoreLedger())
        // 第 1 条被检查点盖住了,不在读回的视图里
        #expect(restored.conversation.entries.map(\.hook) == ["跟着说", "压缩口"])
        // 早先的条目行
        let legacy = try JSONDecoder().decode(ItemRecord.self, from: Data(#"{"role":"user","text":"旧","ledgerSeq":7}"#.utf8))
        #expect(legacy.hook == nil)
        #expect(legacy.ledgerEntry?.hook == nil)
    }
}

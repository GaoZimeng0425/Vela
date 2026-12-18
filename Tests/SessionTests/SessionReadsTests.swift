import Foundation
import Testing
import AgentCore
import SessionCore
@testable import Session

/// 从会话事件读出来的几样(ADR-0033 第 11.6 节):翻记录查账、任务卡与档案的读法、切回摘要与启动时接回哪一场、保留期清理。
/// 场景都在内存里的一场会话上摆好事件,再整体挪到指定的时刻落盘(事件的时刻只能追加时记,这里经编码改 `time`)。
@Suite("会话读路径", .timeLimit(.minutes(1)))
struct SessionReadsTests {
    /// 数到第几次(给 @Sendable 的闭包用)
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private static let day: TimeInterval = 86_400
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    /// 记下交来的原料、交来那一刻文件在不在;返回预先给定的「没补进」清单
    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ArchiveSources] = []
        private var presence: [String: Bool] = [:]
        let root: URL
        let watch: [String]
        let failing: Set<String>
        init(root: URL, watch: [String], failing: Set<String> = []) {
            self.root = root
            self.watch = watch
            self.failing = failing
        }
        func ensure(_ collect: ArchiveCollector) -> Set<String> {
            let sources = collect { _ in true }
            lock.withLock {
                seen.append(sources)
                for id in watch { presence[id] = FileManager.default.fileExists(atPath: root.appendingPathComponent("\(id).jsonl").path) }
            }
            return failing
        }
        var sources: [ArchiveSources] { lock.withLock { seen } }
        var presentWhenAsked: [String: Bool] { lock.withLock { presence } }
    }

    private func exists(_ root: URL, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("\(id).jsonl").path)
    }

    private func file(_ root: URL, _ id: String) -> URL { root.appendingPathComponent("\(id).jsonl") }

    /// 把内存里摆好的一场会话落进 `sessions`:事件的时刻从 `at` 起逐条加 1 毫秒,文件修改时间设成 `modified`;
    /// `live` 为假时落盘后从登记处拿掉(上一个进程留下的),为真时留着(本进程还在用)
    @discardableResult
    private func store(_ script: ChatScript, as id: String, kind: String = AgentSessions.dialogueKind, at date: Date,
                       modified: Date? = nil, live: Bool = false, taskRun: TaskRunHeader? = nil,
                       in sessions: AgentSessions, root: URL) async throws -> SessionLog {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var seed: [SessionEvent] = []
        for (offset, event) in script.session.snapshotEvents().enumerated() {
            var object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any])
            object["time"] = Int64(date.timeIntervalSince1970 * 1000) + Int64(offset)
            seed.append(try decoder.decode(SessionEvent.self, from: try JSONSerialization.data(withJSONObject: object)))
        }
        let session = try sessions.store.create(id, seed: seed,
                                                meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: kind, taskRun: taskRun)))
        // 不留着的经 `retire` 放下:它等写盘的句柄关掉,紧接着的接回(`latestDialogue`)才不会撞上「已有持有者」
        if live {
            try await sessions.store.flush(session)
        } else {
            await sessions.retire(session)
        }
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file(root, id).path)
        }
        return session
    }

    /// 一场对话:说了几句、回复几句(检查点与工具另摆)
    private func dialogue(_ said: [String], replies: [String] = []) throws -> ChatScript {
        var script = try ChatScript()
        for text in said { try script.say(text) }
        for text in replies { try script.reply(AgentCore.AssistantMessage(text: text, calls: [])) }
        return script
    }

    /// 一场任务会话:开场一句任务说明、一步执行过的调用(结果两行)、一步只补了「未执行」结果的调用;`ended` 时带收尾记录
    private func taskRun(taskID: String, ended: Bool) throws -> ChatScript {
        var script = try ChatScript()
        try script.say("〔任务 \(taskID) · desktop〕\n扫下载文件夹\n只列不删")
        try script.reply(AgentCore.AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "run_script", args: [:]),
                                                                     ToolCall(id: "c2", name: "look", args: [:])]))
        try script.put(.toolCall(ToolCallData(turn: 1, step: 1, callId: "c1", name: "run_script", arguments: "{}")))
        try script.result(callID: "c1", "列出了 7 个文件\n第二行")
        try script.result(callID: "c2", "未执行:一次只执行一个动作", ok: false)
        if ended {
            let end = TaskRunEnd(result: "completed", conclusion: "7 个安装包", noticesRead: 1, unreadNotices: ["顺便看下大小"])
            let data = try #require(JSONValue.parse(String(decoding: JSONEncoder().encode(end), as: UTF8.self)))
            try script.put(.plugin(PluginRecord(type: VelaRecordType.taskRunEnd.rawValue, data: data)))
        }
        return script
    }

    // MARK: - 翻记录查账

    /// 两场对话:旧的 10 天前(「清理旧的」+ 回复),新的 1 天前(「清理新的」、一次翻记录自己的调用、一份观察、一次 shell)
    private func twoDialogues(_ sessions: AgentSessions, root: URL) async throws {
        let old = try dialogue(["用户说:「清理旧的」"], replies: ["好"])
        try await store(old, as: sessionID(Self.base, suffix: "aaaaaa"), at: Self.base, modified: Self.base, in: sessions, root: root)
        var new = try ChatScript()
        try new.say("用户说:「清理新的」")
        try new.reply(AgentCore.AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "search_history", args: ["query": "清理"]),
                                                                   ToolCall(id: "c2", name: "shell", args: [:])]))
        try new.result(callID: "c1", "清理 的上次结果")
        try new.observe()
        try new.result(callID: "c2", "清理完成")
        try await store(new, as: sessionID(Self.base.addingTimeInterval(9 * Self.day), suffix: "bbbbbb"),
                        at: Self.base.addingTimeInterval(9 * Self.day), modified: Self.base.addingTimeInterval(9 * Self.day),
                        in: sessions, root: root)
    }

    private var wholeRange: DateInterval { DateInterval(start: Self.base.addingTimeInterval(-Self.day), end: Self.base.addingTimeInterval(20 * Self.day)) }

    @Test("当前这场与搁下的旧对话都查,旧对话标序号;观察与跳过的工具结果不算;按时间从旧到新")
    func searchesArchivedDialogues() async throws {
        let (sessions, root) = try tempSessions("search")
        try await twoDialogues(sessions, root: root)
        // 最新的一场只记了一句话的录音:不算一场对话,不占「第几场」的号
        var utterance = try ChatScript()
        try utterance.put(.plugin(PluginRecord(type: VelaRecordType.utterance.rawValue,
                                               data: .object(["said": .string("打开日历"), "transcript": .string("打开日历")]))))
        try await store(utterance, as: sessionID(Self.base.addingTimeInterval(10 * Self.day), suffix: "000003"),
                        at: Self.base.addingTimeInterval(10 * Self.day), modified: Self.base.addingTimeInterval(10 * Self.day),
                        in: sessions, root: root)
        let result = await sessions.search("清理", in: wholeRange, skippingTools: ["search_history"])
        #expect(!result.incomplete)
        #expect(result.hits.map(\.book) == [1, 0, 0])
        #expect(result.hits.map(\.seq) == [0, 0, 5])
        #expect(result.hits.map(\.text) == ["用户说:「清理旧的」", "用户说:「清理新的」", "shell:清理完成"])
        // 事件时刻:同一场里逐条相差 1 毫秒
        let expected = [Self.base, Self.base.addingTimeInterval(9 * Self.day), Self.base.addingTimeInterval(9 * Self.day + 0.005)]
        #expect(zip(result.hits.map(\.at), expected).allSatisfy { abs($0.timeIntervalSince($1)) < 0.0005 })
    }

    @Test("挂钩追加的话、进过收件口的事件(任务结果)都查得到;观察查不到")
    func searchCoversHookAndEventInputs() throws {
        var script = try ChatScript()
        try script.startTurn(1)
        try script.receive(id: "event:5", text: "〔任务结果 · 任务 t-1 完成〕\n结论:清理好了")
        try script.record(id: "event:5", text: "〔任务结果 · 任务 t-1 完成〕\n结论:清理好了")
        try script.say("顺手清理一下桌面", hook: "跟着说")
        try script.observe()  // 文字是「屏幕」
        let range = DateInterval(start: .distantPast, end: .distantFuture)
        let events = script.session.snapshotEvents()
        #expect(AgentSessions.hits(in: events, book: 0, matching: "清理", range: range, skippingTools: []).map(\.text)
                == ["〔任务结果 · 任务 t-1 完成〕\n结论:清理好了", "顺手清理一下桌面"])
        #expect(AgentSessions.hits(in: events, book: 0, matching: "屏幕", range: range, skippingTools: []).isEmpty)
    }

    @Test("开轮的那一句读走了、轮还没开进程就退出:重启后放回收件口接着处理,入账一次")
    func restartReturnsClaimBeforeTurnStart() async throws {
        let (first, root) = try tempSessions("reads-opening")
        defer { try? FileManager.default.removeItem(at: root) }
        var script = try ChatScript()
        try script.receive(id: "event:1", text: "〔打字 · event:1〕\n用户说:「你好」")
        // 开轮的那一次读走:收件口里那一条被取走、没带结局;日志里还没有 turn/start
        try script.put(.agentInboxSpliced(InboxSplice(target: .nextTurn, start: 0, removedCount: 1, inserted: [])))
        let id = sessionID(Self.base, suffix: "000001")
        try await store(script, as: id, at: Self.base, modified: Self.base, in: first, root: root)

        let reborn = try AgentSessions(root: root) { _ in }
        let model = ControlledModel([ControlledModel.say("你好呀")])
        let session = try #require(await reborn.latestDialogue())
        let main = await makeMainRunner(model, sessions: reborn)
        await main.restore(session)
        await main.beginServing()
        await main.settle()
        #expect(model.requests.count == 1)
        #expect(session.userTexts.filter { $0.contains("你好") }.count == 1)
        #expect(session.inboxQueues.nextTurn.isEmpty && session.inboxQueues.nextStep.isEmpty)
    }

    @Test("时间范围外的不算:只看最近 2 天就不进旧对话;只看 10 天前后就只有旧对话")
    func respectsRange() async throws {
        let (sessions, root) = try tempSessions("search-range")
        try await twoDialogues(sessions, root: root)
        let recent = DateInterval(start: Self.base.addingTimeInterval(8 * Self.day), end: Self.base.addingTimeInterval(20 * Self.day))
        let hits = await sessions.search("清理", in: recent, skippingTools: ["search_history"]).hits
        #expect(hits.allSatisfy { $0.book == 0 })
        #expect(hits.map(\.text) == ["用户说:「清理新的」", "shell:清理完成"])
        let early = DateInterval(start: Self.base.addingTimeInterval(-Self.day), end: Self.base.addingTimeInterval(Self.day))
        #expect(await sessions.search("清理", in: early).hits.map(\.book) == [1])
    }

    @Test("停止了就不再往下读:读完第一场才停的,只有当前这场")
    func stopsWhenCancelled() async throws {
        let (sessions, root) = try tempSessions("search-cancel")
        try await twoDialogues(sessions, root: root)
        #expect(await sessions.search("清理", in: wholeRange, isCancelled: { true }).hits.isEmpty)
        let reads = Counter()
        let partial = await sessions.search("清理", in: wholeRange, isCancelled: { reads.next() > 1 }).hits
        #expect(!partial.isEmpty && partial.allSatisfy { $0.book == 0 })
    }

    @Test("尾部半个 UTF-8 字符(进程退出时没写完)不连累整场:读得出的照常查得到,不算不全;整场被换成坏内容的查不到、也不算不全")
    func tornTailDoesNotPoisonTheDialogue() async throws {
        let (sessions, root) = try tempSessions("search-torn")
        try await twoDialogues(sessions, root: root)
        let path = file(root, sessionID(Self.base, suffix: "aaaaaa"))
        let whole = try String(contentsOf: path, encoding: .utf8)
        let torn = String(decoding: Data(#"{"ts":"中"#.utf8).dropLast(1), as: UTF8.self)  // 最后半个字符
        try Data((whole + torn).utf8).write(to: path)
        let result = await sessions.search("清理", in: wholeRange, skippingTools: ["search_history"])
        #expect(!result.incomplete)
        #expect(result.hits.map(\.book) == [1, 0, 0])
        // 头还在、后面的内容全坏了:这场一条都查不到,也不报不全(坏行只丢它自己)
        let header = try #require(whole.split(separator: "\n").first.map(String.init))
        try Data((header + "\n坏了,不是 JSON\n").utf8).write(to: path)
        let broken = await sessions.search("清理", in: wholeRange, skippingTools: ["search_history"])
        #expect(!broken.incomplete)
        #expect(broken.hits.allSatisfy { $0.book == 0 } && broken.hits.count == 2)
    }

    @Test("按任务号读一场任务的会话:任务说明去掉开头那行、只算执行过的步骤、收尾记录原样;没有收尾记录为 nil")
    func taskRunIsReadFromEvents() async throws {
        let (sessions, root) = try tempSessions("task-run")
        let ended = try taskRun(taskID: "t-old", ended: true)
        try await store(ended, as: sessionID(Self.base, suffix: "000001"), kind: AgentSessions.taskKind, at: Self.base,
                        taskRun: TaskRunHeader(taskID: "t-old", profile: "desktop", triggerSeq: 3, rootSeq: 1), in: sessions, root: root)
        let crashed = try taskRun(taskID: "t-crash", ended: false)
        try await store(crashed, as: sessionID(Self.base, suffix: "000002"), kind: AgentSessions.taskKind, at: Self.base,
                        taskRun: TaskRunHeader(taskID: "t-crash", profile: "desktop", triggerSeq: 4, rootSeq: 1), in: sessions, root: root)
        let old = try #require(await sessions.taskRun(sessionID: sessionID(Self.base, suffix: "000001")))
        #expect(old.taskID == "t-old" && old.kind == "desktop")
        #expect(old.instruction == "扫下载文件夹\n只列不删")
        #expect(old.steps == [.init(tool: "run_script", note: "列出了 7 个文件")])
        #expect(old.end == TaskRunEnd(result: "completed", conclusion: "7 个安装包", noticesRead: 1, unreadNotices: ["顺便看下大小"]))
        #expect(old.endedAt != nil)
        let interrupted = try #require(await sessions.taskRun(sessionID: sessionID(Self.base, suffix: "000002")))
        #expect(interrupted.end == nil && interrupted.endedAt == nil)
        // 某一步的全文与那条回复的用量
        let detail = await sessions.taskStepResult(sessionID: old.journalID, callID: "c1")
        #expect(detail?.ok == true && detail?.detail == "列出了 7 个文件\n第二行")
        #expect(await sessions.taskStepResult(sessionID: old.journalID, callID: "没有这个调用") == nil)
        #expect(await sessions.stepUsage(sessionID: old.journalID, callID: "c1") == nil)  // 接口没回报用量
    }

    @Test("某一步那条回复回报过用量:按调用 id 找到那条回复")
    func stepUsageIsReadFromTheReply() async throws {
        let (sessions, root) = try tempSessions("step-usage")
        var script = try ChatScript()
        try script.say("用户说:「做」")
        let usage = AgentCore.TokenUsage(input: 1200, output: 30, cachedInput: 100, reasoningOutput: nil, total: 1230)
        try script.reply(AgentCore.AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]), usage: usage)
        try script.result(callID: "c1", "好了")
        try script.reply(AgentCore.AssistantMessage(text: "做完了", calls: []))
        let id = sessionID(Self.base, suffix: "000001")
        try await store(script, as: id, kind: AgentSessions.taskKind, at: Self.base, in: sessions, root: root)
        #expect(await sessions.stepUsage(sessionID: id, callID: "c1") == AgentCore.TokenUsage(input: 1200, output: 30, cachedInput: 100,
                                                                                            reasoningOutput: nil, total: 1230))
    }

    @Test("外来的 id(../../x 这类)不读盘:按任务号取为 nil、记录状况当作不在")
    func malformedIDNotRead() async throws {
        let (sessions, root) = try tempSessions("malformed-id")
        let run = try taskRun(taskID: "t-1", ended: true)
        let id = sessionID(Self.base, suffix: "aaaaaa")
        try await store(run, as: id, kind: AgentSessions.taskKind, at: Self.base,
                        taskRun: TaskRunHeader(taskID: "t-1", profile: "desktop", triggerSeq: 1, rootSeq: 1), in: sessions, root: root)
        #expect(await sessions.taskRun(sessionID: id) != nil)  // 对照:正常 id 读得出
        #expect(await sessions.segmentState(id: id) == .readable)
        #expect(await sessions.taskRun(sessionID: "../../x") == nil)
        #expect(await sessions.segmentState(id: "../../x") == .missing)
        await #expect(throws: SessionError.self) { try await sessions.events(of: "../../x") }  // 冷读也先核对写法
    }

    // MARK: - 切回列表与启动时接回哪一场

    @Test("启动时接回最近一场有内容的对话:只记了一句话的录音、什么都没记的那场跳过;只有收件口里留着没读输入的也算有内容")
    func latestDialogueSkipsEmptyOnes() async throws {
        let (sessions, root) = try tempSessions("latest")
        let real = try dialogue(["用户说:「一」", "用户说:「二」"], replies: ["好", "好"])
        try await store(real, as: sessionID(Self.base, suffix: "000001"), at: Self.base, modified: Self.base, in: sessions, root: root)
        var utterance = try ChatScript()
        try utterance.put(.plugin(PluginRecord(type: VelaRecordType.utterance.rawValue,
                                               data: .object(["said": .string("打开日历"), "transcript": .string("打开日历")]))))
        try await store(utterance, as: sessionID(Self.base.addingTimeInterval(Self.day), suffix: "000002"),
                        at: Self.base.addingTimeInterval(Self.day), modified: Self.base.addingTimeInterval(Self.day), in: sessions, root: root)
        #expect(await sessions.latestDialogue()?.id == sessionID(Self.base, suffix: "000001"))

        // 最新的一场只收下了一句话、还没读就退出了:有可接的内容
        var pending = try ChatScript()
        try pending.receive(id: "event:9", text: "〔打字 · event:9〕\n用户说:「在吗」")
        try await store(pending, as: sessionID(Self.base.addingTimeInterval(2 * Self.day), suffix: "000003"),
                        at: Self.base.addingTimeInterval(2 * Self.day), modified: Self.base.addingTimeInterval(2 * Self.day), in: sessions, root: root)
        let latest = try #require(await sessions.latestDialogue())
        #expect(latest.id == sessionID(Self.base.addingTimeInterval(2 * Self.day), suffix: "000003"))
        #expect(latest.inboxQueues.nextTurn.map(\.id) == ["event:9"])
    }

    @Test("切回列表的摘要:第一句用户原话、用户的话与回复一共几条、最后一次写入的时刻;只有录音那场是 nil")
    func dialogueSummary() async throws {
        let (sessions, root) = try tempSessions("summary")
        let real = try dialogue(["用户说:「一」"], replies: ["好"])
        try await store(real, as: sessionID(Self.base, suffix: "000001"), at: Self.base, modified: Self.base.addingTimeInterval(Self.day),
                        in: sessions, root: root)
        let stored = await sessions.stored(kind: AgentSessions.dialogueKind)
        #expect(stored.count == 1)
        #expect(await sessions.dialogueSummary(try #require(stored.first))
                == ResumableConversation(id: sessionID(Self.base, suffix: "000001"), lastAt: Self.base.addingTimeInterval(Self.day),
                                         firstSaid: "一", messageCount: 2))
    }

    // MARK: - 保留期清理

    @Test("要删的任务会话先交给对账(任务说明、执行过的步骤、收尾记录),对完才删;30 天内的与最新一场对话不删")
    func pruneHandsOverTaskRunsThenDeletes() async throws {
        let (sessions, root) = try tempSessions("prune-runs")
        let old = sessionID(Self.base, suffix: "000001"), crashed = sessionID(Self.base, suffix: "000002"),
            recent = sessionID(Self.base, suffix: "000003")
        for (id, taskID, ended, age) in [(old, "t-old", true, 40.0), (crashed, "t-crash", false, 40.0), (recent, "t-new", true, 1.0)] {
            let script = try taskRun(taskID: taskID, ended: ended)
            try await store(script, as: id, kind: AgentSessions.taskKind, at: Self.base,
                            modified: Date().addingTimeInterval(-age * Self.day),
                            taskRun: TaskRunHeader(taskID: taskID, profile: "desktop", triggerSeq: 1, rootSeq: 1), in: sessions, root: root)
        }
        let collector = Collector(root: root, watch: [old, crashed])
        await sessions.prune(ensureArchived: collector.ensure)
        let sources = try #require(collector.sources.first)
        #expect(sources.taskRuns.map(\.taskID) == ["t-old", "t-crash"])
        #expect(sources.taskRuns.first?.steps == [.init(tool: "run_script", note: "列出了 7 个文件")])
        // 先补后删:交来时要删的还在,对完才删;30 天内的留着
        #expect(collector.presentWhenAsked == [old: true, crashed: true])
        #expect(!exists(root, old) && !exists(root, crashed))
        #expect(exists(root, recent))
    }

    @Test("补不进的那份这次不删(连同附件目录),其余照删;不接对账照旧删")
    func unarchivedKept() async throws {
        let (sessions, root) = try tempSessions("prune-keep")
        let first = sessionID(Self.base, suffix: "000001"), second = sessionID(Self.base, suffix: "000002")
        for id in [first, second] {
            let script = try taskRun(taskID: "t-\(id.suffix(6))", ended: true)
            try await store(script, as: id, kind: AgentSessions.taskKind, at: Self.base, modified: Date().addingTimeInterval(-40 * Self.day),
                            taskRun: TaskRunHeader(taskID: "t-\(id.suffix(6))", profile: "desktop", triggerSeq: 1, rootSeq: 1),
                            in: sessions, root: root)
        }
        let attachments = root.appendingPathComponent(second, isDirectory: true)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        await sessions.prune(ensureArchived: Collector(root: root, watch: [], failing: [second]).ensure)
        #expect(!exists(root, first))
        #expect(exists(root, second))
        #expect(FileManager.default.fileExists(atPath: attachments.path))
        await sessions.prune()
        #expect(!exists(root, second))
        #expect(!FileManager.default.fileExists(atPath: attachments.path))  // 会话删了,附件目录跟着删
    }

    @Test("要删的对话里的检查点先交给对账(出处 = 会话 id + 事件序号);最新那场对话里的不交,补不进的那场这次不删")
    func pruneHandsOverCheckpoints() async throws {
        func withCheckpoint() throws -> ChatScript {
            var script = try dialogue(["用户说:「一」", "用户说:「二」"], replies: ["好"])
            try script.compact(shadowing: script.session.snapshotEvents())
            try script.say("用户说:「三」")
            return script
        }
        func threeDialogues(_ sessions: AgentSessions, _ root: URL, suffix: String) async throws -> [String] {
            var ids: [String] = []
            for (index, age) in [40.0, 35.0, 31.0].enumerated() {
                let id = sessionID(Self.base.addingTimeInterval(Double(index) * Self.day), suffix: suffix)
                try await store(try withCheckpoint(), as: id, at: Self.base, modified: Date().addingTimeInterval(-age * Self.day),
                                in: sessions, root: root)
                ids.append(id)
            }
            return ids
        }
        let (sessions, root) = try tempSessions("prune-checkpoints")
        let ids = try await threeDialogues(sessions, root, suffix: "aaaaaa")
        let collector = Collector(root: root, watch: ids)
        await sessions.prune(ensureArchived: collector.ensure)
        let checkpoints = try #require(collector.sources.first?.checkpoints)
        #expect(checkpoints.map { "\($0.journalID ?? "-") #\($0.ledgerSeq) \($0.text)" } == ["\(ids[0]) #5 摘要", "\(ids[1]) #5 摘要"])
        // 先补后删:交来时都还在;对完删掉过了保留期的两场,最新那场对话(哪怕也过了保留期)留着
        #expect(collector.presentWhenAsked == [ids[0]: true, ids[1]: true, ids[2]: true])
        #expect(ids.map { exists(root, $0) } == [false, false, true])

        // 同样的三场,第一场补不进:它这次不删
        let (other, otherRoot) = try tempSessions("prune-checkpoints-keep")
        let otherIDs = try await threeDialogues(other, otherRoot, suffix: "bbbbbb")
        await other.prune(ensureArchived: Collector(root: otherRoot, watch: [], failing: [otherIDs[0]]).ensure)
        #expect(otherIDs.map { exists(otherRoot, $0) } == [true, false, true])
    }

    @Test("首行是会话头、却读不成一场会话的文件:过了保留期也先留着,超过两倍保留期才照删")
    func brokenSessionFileRemovedAfterTwiceRetention() async throws {
        let (sessions, root) = try tempSessions("prune-broken")
        let good = try dialogue(["用户说:「一」"])
        let sample = sessionID(Self.base, suffix: "ffffff")
        try await store(good, as: sample, at: Self.base, in: sessions, root: root)
        let header = try #require(String(contentsOf: file(root, sample), encoding: .utf8).split(separator: "\n").first.map(String.init))
        let young = sessionID(Self.base, suffix: "000001"), old = sessionID(Self.base, suffix: "000002"), fresh = sessionID(Self.base, suffix: "000003")
        for id in [young, old, fresh] { try Data((header + "\n坏了,不是 JSON\n").utf8).write(to: file(root, id)) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * Self.day)], ofItemAtPath: file(root, young).path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-61 * Self.day)], ofItemAtPath: file(root, old).path)
        await sessions.prune()
        #expect(exists(root, young) && !exists(root, old) && exists(root, fresh))
    }

    @Test("本进程还在用的会话不删(哪怕文件很旧);点名的也不删")
    func liveAndProtectedKept() async throws {
        func put(_ sessions: AgentSessions, _ root: URL, _ suffix: String, live: Bool = false) async throws -> String {
            let id = sessionID(Self.base, suffix: suffix)
            try await store(try taskRun(taskID: "t-\(suffix)", ended: true), as: id, kind: AgentSessions.taskKind, at: Self.base,
                            modified: Date().addingTimeInterval(-40 * Self.day), live: live,
                            taskRun: TaskRunHeader(taskID: "t-\(suffix)", profile: "desktop", triggerSeq: 1, rootSeq: 1),
                            in: sessions, root: root)
            return id
        }
        let (sessions, root) = try tempSessions("prune-live")
        let live = try await put(sessions, root, "000001", live: true)
        let idle = try await put(sessions, root, "000002")
        await sessions.prune()
        #expect(exists(root, live) && !exists(root, idle))
        let (other, otherRoot) = try tempSessions("prune-protect")
        let protected = try await put(other, otherRoot, "000001")
        let unprotected = try await put(other, otherRoot, "000002")
        await other.prune(protecting: [protected])
        #expect(exists(otherRoot, protected) && !exists(otherRoot, unprotected))
    }

    @Test("转换器的归档目录与暂存目录不按龄清;会话文件已经不在的附件目录过了保留期就清;旧格式记录连附件目录一起不碰")
    func pruneKeepsUpgradeDirectories() async throws {
        let (sessions, root) = try tempSessions("prune-dirs")
        let old = Date().addingTimeInterval(-40 * Self.day)
        let archive = root.appendingPathComponent(SessionUpgrade.archiveDirName, isDirectory: true)
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        let orphan = root.appendingPathComponent(sessionID(Self.base, suffix: "b6c866"), isDirectory: true)
        let legacy = root.appendingPathComponent(sessionID(Self.base, suffix: "c6c866"), isDirectory: true)
        for dir in [archive, staging, orphan, legacy] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("keep.txt"))
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }
        // 旧格式的记录文件(首行不是会话头)还在根下:它不是这里管的,附件目录留着
        try Data("{\"ts\":1,\"entry\":{}}\n".utf8).write(to: file(root, sessionID(Self.base, suffix: "c6c866")))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file(root, sessionID(Self.base, suffix: "c6c866")).path)
        await sessions.prune()
        #expect(FileManager.default.fileExists(atPath: archive.appendingPathComponent("keep.txt").path))
        #expect(FileManager.default.fileExists(atPath: staging.appendingPathComponent("keep.txt").path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))  // 同样旧的、会话文件已经不在的附件目录照常被清
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("放下一场会话:写盘的句柄跟着关掉,下一个来接的马上接得回来(不撞「已有持有者」)")
    func retireReleasesWriteOwnership() async throws {
        let (first, root) = try tempSessions("reads-retire")
        defer { try? FileManager.default.removeItem(at: root) }
        let second = try AgentSessions(root: root) { _ in }
        let start = try first.create(kind: AgentSessions.dialogueKind)
        await first.retire(start)
        var id = start.id
        // 两个「进程」轮流接回同一场、记一句、放下的,接连二十次
        for round in 0..<20 {
            let next = round % 2 == 0 ? second : first
            let session = try await next.open(id)
            try session.append(.userMessage(userMessage(id: "event:\(round)", text: "第 \(round) 轮")), surfaceOp: .append)
            await next.retire(session)
            id = session.id
        }
        // 二十句都在盘上(每次接回落在用户的话后面还会补一条结束标记,这里只数用户的话)
        let said = try await second.events(of: id).compactMap { event -> String? in
            if case .userMessage(let message) = event.data { return SessionRequestAssembly.text(of: message.content) }
            return nil
        }
        #expect(said == (0..<20).map { "第 \($0) 轮" })
    }
}

import XCTest
import Foundation
import AgentCore
import SessionCore
@testable import Session

// 旧记录 → 新事件日志转换器的手造测试(设计报告第 5 节):fixture 用现有的 JournalLine 等 Codable
// 类型编码后写进临时目录,逐行型覆盖 + 场景覆盖,断言第 4 节的每一项核对与 3.0 节的事件顺序。
// 压缩路径本机数据里一条都没有,全靠这里钉住。

final class SessionUpgradeTests: XCTestCase {
    // MARK: - fixture

    private let base = Date(timeIntervalSince1970: 1_766_000_000)

    private func at(_ seconds: Double) -> Date {
        base.addingTimeInterval(seconds)
    }

    private func line(_ id: String, _ seq: Int, _ entry: JournalEntry, _ time: Date) -> JournalLine {
        JournalLine(sessionId: id, seq: seq, timestamp: time, entry: entry, timing: nil)
    }

    private func agentStart(model: String = "test-model") -> JournalEntry {
        .sessionStart(.init(kind: .agent, frontApp: nil, model: model))
    }

    private func taskStart(taskID: String, model: String = "task-model") -> JournalEntry {
        .sessionStart(.init(kind: .task, frontApp: "com.example.front", model: model,
                            input: nil,
                            taskRun: .init(taskID: taskID, profile: "desktop", triggerSeq: 7, rootSeq: 3)))
    }

    /// 人话输入(主 Agent 的落盘写法)。
    private func said(_ text: String) -> String {
        "用户说:「\(text)」"
    }

    private func userItem(_ text: String, inboxId: String? = nil, ledgerSeq: Int? = nil,
                          hook: String? = nil) -> JournalEntry {
        .item(ItemRecord(item: .user(text), inboxId: inboxId, ledgerSeq: ledgerSeq, hook: hook))
    }

    private func requestEntry(_ seq: Int, system: String, model: String = "test-model",
                              tools: [ToolSpec], memoryCatalog: String? = nil) -> JournalEntry {
        .ledgerRecord(LedgerEntry(seq: seq, kind: .request(RequestConfig(system: system, tools: tools, model: model,
                                                                         memoryCatalog: memoryCatalog))))
    }

    /// `sentSeqs` 是发出当时的模型视图(套观察规则后),不含回复自己。
    private func assistantItem(_ text: String, calls: [ToolCall] = [], ledgerSeq: Int, requestSeq: Int,
                               sentSeqs: [Int], model: String = "test-model", usage: AgentCore.TokenUsage? = nil,
                               runtimeContext: String? = nil) -> JournalEntry {
        .item(ItemRecord(item: .assistant(AssistantMessage(text: text, calls: calls)), model: model,
                         ledgerSeq: ledgerSeq,
                         requestStamp: RequestStamp(requestSeq: requestSeq, sentSeqs: sentSeqs, runtimeContext: runtimeContext),
                         usage: usage))
    }

    private func toolResultItem(callID: String, name: String, ok: Bool, detail: String, ledgerSeq: Int,
                                effect: ActionEffect? = nil, image: String? = nil, ms: Int? = nil) -> JournalEntry {
        .item(ItemRecord(item: .toolResult(callID: callID, name: name,
                                           result: ToolResult(ok: ok, detail: detail, effect: effect)),
                         image: image, ms: ms, ledgerSeq: ledgerSeq))
    }

    private func observationItem(_ text: String, capturedAt: TimeInterval, ledgerSeq: Int, ms: Int? = nil) -> JournalEntry {
        .item(ItemRecord(item: .observation(Observation(text: text, capturedAt: capturedAt)),
                         ms: ms, ledgerSeq: ledgerSeq))
    }

    private func compactionStartEntry(_ seq: Int) -> JournalEntry {
        .ledgerRecord(LedgerEntry(seq: seq, kind: .compactionStart(CompactionStart(reason: .stepBoundary))))
    }

    private func compactionSummaryEntry(_ seq: Int, covered: [Int], draft: String) -> JournalEntry {
        .ledgerRecord(LedgerEntry(seq: seq, kind: .compactionSummary(CompactionSummary(covered: covered, tokensBefore: 900,
                                                                                       model: "test-model", draft: draft))))
    }

    private func checkpointItem(_ text: String, seq: Int, covering: [Int], summarySeq: Int?) -> JournalEntry {
        let first = covering.first ?? seq
        let last = covering.last ?? seq
        return .item(ItemRecord(item: .user(text), ledgerSeq: seq,
                                mark: .replace(firstSeq: first, lastSeq: last, anchorSeq: first, summarySeq: summarySeq)))
    }

    private func compactionEndEntry(_ seq: Int, failure: String? = nil) -> JournalEntry {
        .ledgerRecord(LedgerEntry(seq: seq, kind: .compactionEnd(CompactionEnd(failure: failure))))
    }

    private func sessionEnd(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String? = nil,
                            grantedRules: [String] = [], taskRun: JournalEntry.TaskRunEnd? = nil) -> JournalEntry {
        .sessionEnd(.init(outcome: outcome, reason: reason, grantedRules: grantedRules, totalMs: 1_000, taskRun: taskRun))
    }

    private let tool = ToolSpec(name: "look", description: "看一眼屏幕",
                                parameters: [ToolParam(type: "string", name: "what", description: "看什么", required: true)])

    private func writeSession(_ root: URL, id: String, lines: [JournalLine]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = Data()
        for json in lines {
            data += try encoder.encode(json)
            data.append(0x0A)
        }
        try data.write(to: root.appendingPathComponent("\(id).jsonl"))
    }

    private func makeRoot() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upgrade-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 断言帮手

    /// 一场会话:干跑(规划 + 种子构造 + 写暂存 + 核对),交回报告项、读回的事件与暂存目录。
    private func convert(_ journalRoot: URL) async throws
        -> (items: [SessionUpgradeReport.Item], events: [String: [SessionEvent]], staging: URL) {
        let staging = makeRoot()
        let report = try await SessionUpgrade.dryRun(journalRoot: journalRoot, stagingRoot: staging)
        var events: [String: [SessionEvent]] = [:]
        for item in report.items where !item.segments.isEmpty {
            if let stored = try? await SessionUpgradeVerifier.readStoredEvents(stagingRoot: staging, sessionID: item.sessionID) {
                events[item.sessionID] = stored
            }
        }
        return (report.items, events, staging)
    }

    private func storedHeader(_ staging: URL, _ id: String) async throws -> SessionHeader {
        let persistence = try JSONLSessionPersistence(root: staging)
        guard let snapshot = try await persistence.stat(id) else {
            throw NSError(domain: "SessionUpgradeTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "暂存里找不到会话头:\(id)"])
        }
        return snapshot.header
    }

    private func eventTypes(_ events: [SessionEvent]) -> [String] {
        events.map(\.type)
    }

    private func assertPassed(_ item: SessionUpgradeReport.Item, file: StaticString = #filePath, line: UInt = #line) {
        for (key, result) in item.checks.sorted(by: { $0.key < $1.key }) {
            if case .failed(let reason) = result {
                XCTFail("\(item.sessionID) 的 \(key) 核对不过:\(reason)", file: file, line: line)
            }
        }
        XCTAssertTrue(item.passed, "\(item.sessionID) 未通过全部核对", file: file, line: line)
    }

    private func assertFailed(_ item: SessionUpgradeReport.Item, _ key: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed = item.checks[key] else {
            XCTFail("\(item.sessionID) 的 \(key) 应当不过:\(String(describing: item.checks[key]))", file: file, line: line)
            return
        }
    }

    private func assertSequence(_ events: [SessionEvent], _ expected: [String],
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(eventTypes(events), expected, file: file, line: line)
    }

    private func messageIDs(_ events: [SessionEvent]) -> [String] {
        events.compactMap { event -> String? in
            switch event.data {
            case .userMessage(let m): return m.id
            case .assistantMessage(let d): return d.message.id
            case .systemMessage(let d): return d.message.id
            case .toolResult(let d): return d.message.id
            default: return nil
            }
        }
    }

    private func textOfBlock(_ block: ContentBlock) -> String {
        if case .text(let text) = block { return text.text }
        return ""
    }

    // MARK: - 多段链 + 主要行型

    func testMultiSegmentChainWithMainLineTypes() async throws {
        let root = makeRoot()
        // 段 A:开场输入(带旁注)、请求配置、带一次调用的回复、门控、结果、收尾(带放行记忆)。
        let a = "20261218-010000-aaaaaa"
        let aLines = [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, .inboxNote(.init(id: "event:1", slot: .followUp, text: said("你好"), source: .text)), at(1)),
            line(a, 2, userItem(said("你好"), inboxId: "event:1", ledgerSeq: 1), at(2)),
            line(a, 3, requestEntry(2, system: "SYS", tools: [tool], memoryCatalog: "MEMORY"), at(3)),
            line(a, 4, assistantItem("好的,我看一下", calls: [ToolCall(id: "call-1", name: "look",
                                                                      arguments: .object(["what": .string("screen")]))],
                                     ledgerSeq: 3, requestSeq: 2, sentSeqs: [1], usage: .init(input: 100, output: 10),
                                     runtimeContext: "RUNTIME"), at(4)),
            line(a, 5, .gate(GateDecision(callID: "call-1", tool: "look", ruleID: "r1", reason: "需要放行",
                                          outcome: .approved, waitMs: 120, always: true)), at(5)),
            line(a, 6, toolResultItem(callID: "call-1", name: "look", ok: true, detail: "看到了", ledgerSeq: 4,
                                      effect: .confirmed, image: "tool-4.jpg", ms: 55), at(6)),
            line(a, 7, sessionEnd(.done, grantedRules: ["r1"]), at(7)),
        ]
        try writeSession(root, id: a, lines: aLines)
        // 段 B:接续,插队读进来的输入 + 一次无调用的收尾回复。
        let b = "20261218-010100-bbbbbb"
        let bLines = [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .continuation(.init(from: a, ledgerItems: 4)), at(61)),
            line(b, 2, .inboxNote(.init(id: "event:2", slot: .steer, text: said("再说一遍"), source: .voice)), at(62)),
            line(b, 3, userItem(said("再说一遍"), inboxId: "event:2", ledgerSeq: 5), at(63)),
            line(b, 4, assistantItem("好的", ledgerSeq: 6, requestSeq: 2, sentSeqs: [1, 3, 4, 5]), at(64)),
            line(b, 5, sessionEnd(.done), at(65)),
        ]
        try writeSession(root, id: b, lines: bLines)

        let (items, events, staging) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .book)
        XCTAssertEqual(items[0].sessionID, b)
        XCTAssertEqual(items[0].segments, [a, b])
        assertPassed(items[0])
        let log = try XCTUnwrap(events[b])
        // 事件顺序照设计报告 3.0:step/start → system → user → request/header → request/context →
        // 请求尾部插件(目录、状态块)→ assistant → tool/call → gate → tool/result → step/end →
        // gate-rules → turn/end;第二段接着一轮。
        assertSequence(log, [
            "turn/start", "step/start",
            "system/message", "user/message",
            "request/header", "request/context", "vela/request-tail", "vela/request-tail",
            "assistant/message", "tool/call", "vela/gate", "tool/result",
            "step/end", "vela/gate-rules", "turn/end",
            "turn/start", "step/start", "user/message", "assistant/message", "step/end", "turn/end",
            "session/end-seed",
        ])
        // 事件字段抽查。
        if case .requestHeader(let header) = log[4].data {
            XCTAssertEqual(header.reason, .initial)
            XCTAssertEqual(header.header.config.model, "test-model")
            XCTAssertEqual(header.header.tools?.map(\.name), ["look"])
            if case .object(let parameters)? = header.header.tools?.first?.parameters {
                XCTAssertEqual(parameters["type"], .string("object"))
            } else {
                XCTFail("工具 schema 缺 parameters")
            }
        } else {
            XCTFail("第 4 条应是 request/header")
        }
        if case .assistantMessage(let data) = log[8].data {
            XCTAssertEqual(data.turn, 1)
            XCTAssertEqual(data.step, 1)
            XCTAssertEqual(data.message.source.model, "test-model")
            XCTAssertEqual(data.usage?.inputTokens, 100)
            if case .toolCall(let call)? = data.message.content.last {
                XCTAssertEqual(call.id, "call-1")
                if case .object(let arguments)? = AgentCore.JSONValue.parse(call.arguments) {
                    XCTAssertEqual(arguments["what"], .string("screen"))
                } else {
                    XCTFail("参数应能按 JSON 解析")
                }
            } else {
                XCTFail("回复内容里应有 tool-call 块")
            }
        } else {
            XCTFail("第 8 条应是 assistant/message")
        }
        if case .toolResult(let data) = log[11].data {
            XCTAssertNil(data.message.isError)
            if case .object(let meta)? = data.meta {
                // effect 随 ActionEffect 的 Codable 形状原样进 meta(与旧记录逐字相同)
                XCTAssertEqual(meta["effect"], .object(["confirmed": .object([:])]))
                XCTAssertEqual(meta["image"], .string("tool-4.jpg"))
                XCTAssertEqual(meta["ms"], .number(55))
            } else {
                XCTFail("结果 meta 应带 effect/image/ms")
            }
        } else {
            XCTFail("第 11 条应是 tool/result")
        }
        if case .plugin(let gateRules) = log[13].data {
            XCTAssertEqual(gateRules.type, "vela/gate-rules")
            XCTAssertEqual(gateRules.data["grantedRules"], .array([.string("r1")]))
        } else {
            XCTFail("第 13 条应是 vela/gate-rules")
        }
        if case .turnEnd(let end) = log[14].data {
            XCTAssertEqual(end.reason, .completed)
        } else {
            XCTFail("第 14 条应是 turn/end")
        }
        // 读走的旁注:id 与 user/message 对上,不记 splice。
        let userIDs = log.compactMap { event -> String? in
            if case .userMessage(let message) = event.data { return message.id }
            return nil
        }
        XCTAssertEqual(userIDs, ["event:1", "event:2"])
        // 收尾自动补普通 session/end-seed。
        if case .sessionEndSeed(let seed) = log.last?.data {
            XCTAssertNil(seed.inherited)
        } else {
            XCTFail("日志尾应是普通 session/end-seed")
        }
        // 会话头:id、版本、创建时刻(最旧一段首行)、Vela 属性。
        let header = try await storedHeader(staging, b)
        XCTAssertEqual(header.version, SESSION_FORMAT_VERSION)
        XCTAssertEqual(header.id, b)
        XCTAssertEqual(header.createdAt, Int64((base.timeIntervalSince1970 * 1000).rounded()))
        XCTAssertEqual(header.vela?.kind, "agent")
        XCTAssertEqual(header.vela?.model, "test-model")
    }

    // MARK: - 重新开始

    func testRestartArchivesOldBook() async throws {
        let root = makeRoot()
        let a = "20261218-020000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("第一本"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("收到", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let b = "20261218-020100-bbbbbb"
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .ledgerRestart(.init(archived: a)), at(61)),
            line(b, 2, userItem(said("第二本"), ledgerSeq: 1), at(62)),
            line(b, 3, requestEntry(2, system: "SYS", tools: [tool]), at(63)),
            line(b, 4, assistantItem("好的", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(64)),
            line(b, 5, sessionEnd(.done), at(65)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.map(\.sessionID).sorted(), [a, b])
        for item in items { assertPassed(item) }
        // 第二本的事件序:谱系插件在最前,随后才是轮;新账第一段的第一笔请求是 initial。
        let bLog = try XCTUnwrap(events[b])
        assertSequence(bLog, [
            "vela/ledger-restart", "turn/start", "step/start", "system/message", "user/message",
            "request/header", "request/context", "assistant/message", "step/end", "turn/end",
            "session/end-seed",
        ])
        if case .plugin(let restart) = bLog.first?.data {
            XCTAssertEqual(restart.type, "vela/ledger-restart")
            XCTAssertEqual(restart.data["archived"], .string(a))
        } else {
            XCTFail("第一条应是 vela/ledger-restart")
        }
    }

    func testRestartWithNilArchivedOmitsKey() async throws {
        let root = makeRoot()
        let b = "20261218-020200-bbbbbb"
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            // 之前没有账:archived 为 nil,载荷省略这个键。
            line(b, 1, .ledgerRestart(.init(archived: nil)), at(61)),
            line(b, 2, userItem(said("第一本"), ledgerSeq: 1), at(62)),
            line(b, 3, requestEntry(2, system: "SYS", tools: [tool]), at(63)),
            line(b, 4, assistantItem("好的", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(64)),
            line(b, 5, sessionEnd(.done), at(65)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let bLog = try XCTUnwrap(events[b])
        if case .plugin(let restart) = bLog.first?.data {
            XCTAssertEqual(restart.type, "vela/ledger-restart")
            XCTAssertNil(restart.data["archived"])
        } else {
            XCTFail("第一条应是 vela/ledger-restart")
        }
    }

    // MARK: - 切回旧对话

    func testResumeSwitchesBackToOldBook() async throws {
        let root = makeRoot()
        let a = "20261218-030000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("旧账"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("在", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let b = "20261218-030100-bbbbbb"
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .ledgerRestart(.init(archived: a)), at(61)),
            line(b, 2, sessionEnd(.done), at(62)),
        ])
        let c = "20261218-030200-cccccc"
        try writeSession(root, id: c, lines: [
            line(c, 0, agentStart(), at(120)),
            line(c, 1, .ledgerResume(.init(resumed: a, archived: b)), at(121)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(Set(items.map(\.sessionID)), [c, b])
        for item in items { assertPassed(item) }
        // 切回那本:正文在被切回的段里,切回段只有谱系插件,落在日志尾。
        let cLog = try XCTUnwrap(events[c])
        assertSequence(cLog, [
            "turn/start", "step/start", "system/message", "user/message", "request/header",
            "request/context", "assistant/message", "step/end", "turn/end", "vela/ledger-resume",
            "session/end-seed",
        ])
        if case .plugin(let resume) = cLog[cLog.count - 2].data {
            XCTAssertEqual(resume.type, "vela/ledger-resume")
            XCTAssertEqual(resume.data["resumed"], .string(a))
            XCTAssertEqual(resume.data["archived"], .string(b))
        } else {
            XCTFail("日志尾倒数第二条应是 vela/ledger-resume")
        }
        // 头段时间取最旧一段首行,与账头段 id 不同源是预期行为。
        let item = try XCTUnwrap(items.first { $0.sessionID == c })
        XCTAssertEqual(item.segments, [a, c])
    }

    // MARK: - 孤儿旁注

    func testOrphanNotesJoinOlderBook() async throws {
        let root = makeRoot()
        let a = "20261218-040000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("在吗"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("在", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        // 孤儿:比账头新、只有旁注、没有条目的 agent 记录。
        let x = "20261218-040500-ff0000"
        try writeSession(root, id: x, lines: [
            line(x, 0, agentStart(), at(300)),
            line(x, 1, .inboxNote(.init(id: "event:9", slot: .followUp, text: said("接着来"), source: .text)), at(301)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].sessionID, a)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[a])
        XCTAssertEqual(log.last?.type, "session/end-seed")
        XCTAssertEqual(log[log.count - 2].type, "agent/inbox/spliced")
        if case .agentInboxSpliced(let splice) = log[log.count - 2].data {
            XCTAssertEqual(splice.target, .nextTurn)
            XCTAssertEqual(splice.inserted.first?.id, "event:9")
            XCTAssertEqual(splice.inserted.first?.source.kind, "user")
        } else {
            XCTFail("孤儿旁注应是留在收件口的 splice")
        }
        XCTAssertFalse(items[0].notes.contains { $0.contains("丢弃") })
    }

    // MARK: - 悬空调用(下一段开头补记的收尾结果)

    func testDanglingCallFilledByNextSegment() async throws {
        let root = makeRoot()
        let a = "20261218-050000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("点一下"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("", calls: [ToolCall(id: "call-1", name: "look", arguments: .object([:]))],
                                     ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            // 崩溃:没有结果、没有收尾行。
        ])
        let b = "20261218-050100-bbbbbb"
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .continuation(.init(from: a, ledgerItems: 3)), at(61)),
            // 重启补记的「已取消」结果,错位记在下一段开头、第一条 user 之前:属上一轮。
            line(b, 2, toolResultItem(callID: "call-1", name: "look", ok: false, detail: "已取消:会话中途退出", ledgerSeq: 4), at(62)),
            line(b, 3, userItem(said("再点"), ledgerSeq: 5), at(63)),
            line(b, 4, requestEntry(6, system: "SYS", tools: [tool]), at(64)),
            line(b, 5, assistantItem("点好了", ledgerSeq: 7, requestSeq: 6, sentSeqs: [1, 3, 4, 5]), at(65)),
            line(b, 6, sessionEnd(.done), at(66)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[b])
        assertSequence(log, [
            "turn/start", "step/start", "system/message", "user/message", "request/header",
            "request/context", "assistant/message", "tool/call", "tool/result",
            "step/end", "turn/end",
            "turn/start", "step/start", "user/message", "request/header",
            "assistant/message", "step/end", "turn/end",
            "session/end-seed",
        ])
        // 补出的结果属上一轮:轮 1 按 interrupted 收尾,轮 2 在新的 turn/start 之后。
        if case .turnEnd(let end) = log[10].data {
            XCTAssertEqual(end.reason, .interrupted)
            XCTAssertEqual(end.turn, 1)
        } else {
            XCTFail("崩溃的轮应按 interrupted 收尾")
        }
        if case .toolResult(let data) = log[8].data {
            XCTAssertEqual(data.message.isError, true)
            XCTAssertEqual(data.turn, 1)
            XCTAssertEqual(data.step, 1)
        } else {
            XCTFail("第 8 条应是补记的结果")
        }
        // 第二段的 system 与节点 0 相同:不再写 system 事件,请求头的 reason 是 resume。
        if case .requestHeader(let header) = log[14].data {
            XCTAssertEqual(header.reason, .resume)
        } else {
            XCTFail("第 14 条应是第二段第一次请求的 request/header")
        }
    }

    // MARK: - 链尾崩溃(rebuild 补的收尾条目 + interruptedTurnClosers)

    func testCrashedOpenTurnAtChainEnd() async throws {
        let root = makeRoot()
        let a = "20261218-060000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("做两件事"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("", calls: [ToolCall(id: "c1", name: "look", arguments: .object([:])),
                                                 ToolCall(id: "c2", name: "look", arguments: .object([:]))],
                                     ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, toolResultItem(callID: "c1", name: "look", ok: true, detail: "第一件", ledgerSeq: 4), at(4)),
            // c2 没有结果,会话到此中断(链尾)。
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[a])
        assertSequence(log, [
            "turn/start", "step/start", "system/message", "user/message", "request/header",
            "request/context", "assistant/message", "tool/call", "tool/call", "tool/result",
            "tool/result", "step/end", "turn/end", "session/end-seed",
        ])
        // rebuild 补的「已取消」结果在 step/end 之前(上一轮收尾),时间沿用最后真实事件。
        XCTAssertEqual(log[9].time, log[10].time)
        if case .toolResult(let filler) = log[10].data {
            XCTAssertEqual(filler.message.source.callId, "c2")
            XCTAssertEqual(filler.message.isError, true)
        } else {
            XCTFail("第 10 条应是补的「已取消」结果")
        }
        if case .turnEnd(let end) = log[12].data {
            XCTAssertEqual(end.reason, .interrupted)
        } else {
            XCTFail("崩溃的轮按 interrupted 收尾")
        }
    }

    // MARK: - 整块压缩(同一次运行的压缩段;本机数据 0 条,全靠手造)

    func testFullCompactionInSameRun() async throws {
        let root = makeRoot()
        let a = "20261218-070000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("压我"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("第一轮", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            // 崩溃在收尾之前:压缩段接在同一次运行里。
        ])
        let b = "20261218-070100-bbbbbb"
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .continuation(.init(from: a, ledgerItems: 0, sameRun: true)), at(61)),
            line(b, 2, compactionStartEntry(4), at(62)),
            line(b, 3, compactionSummaryEntry(5, covered: [1], draft: "DRAFT"), at(63)),
            line(b, 4, checkpointItem("检查点:压过的内容", seq: 6, covering: [1], summarySeq: 5), at(64)),
            line(b, 5, compactionEndEntry(7), at(65)),
            line(b, 6, requestEntry(8, system: "SYS", tools: [tool]), at(66)),
            line(b, 7, assistantItem("压完了", ledgerSeq: 9, requestSeq: 8, sentSeqs: [6, 3]), at(67)),
            line(b, 8, sessionEnd(.done), at(68)),
        ])
        let (items, events, staging) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[b])
        assertSequence(log, [
            "turn/start", "step/start", "system/message", "user/message", "request/header",
            "request/context", "assistant/message", "step/end",
            "compaction/start", "compaction/summary", "user/message", "compaction/end",
            "step/start", "request/header", "assistant/message", "step/end", "turn/end",
            "session/end-seed",
        ])
        // 压缩事件带所在轮号;检查点按 replace 落位,引用 start、summary 与被盖节点。
        if case .compactionStart(let start) = log[8].data {
            XCTAssertEqual(start.turn, 1)
            XCTAssertEqual(start.compactionId, "legacy:\(b):4")
        } else {
            XCTFail("第 8 条应是 compaction/start")
        }
        if case .userMessage(let checkpoint) = log[10].data {
            XCTAssertEqual(checkpoint.content.first.map { textOfBlock($0) }, "检查点:压过的内容")
        } else {
            XCTFail("第 10 条应是检查点 user/message")
        }
        let covered = try SessionSeq(3)
        let startSeq = try SessionSeq(8)
        let summarySeq = try SessionSeq(9)
        XCTAssertEqual(log[10].surfaceOp, .replace(startSeq: covered, endSeq: covered))
        XCTAssertEqual(log[10].sourceEventSeqs, [startSeq, summarySeq, covered])
        if case .compactionSummary(let summary) = log[9].data {
            XCTAssertEqual(summary.shadowedSeqs, [covered])
            XCTAssertEqual(summary.shadowedTokenCount, 900)
            XCTAssertEqual(summary.llmStreamCall, true)
            XCTAssertEqual(summary.rawOutput?.first.map { textOfBlock($0) }, "DRAFT")
            XCTAssertEqual(summary.summary.first.map { textOfBlock($0) }, "检查点:压过的内容")
        } else {
            XCTFail("第 9 条应是 compaction/summary")
        }
        // 派生历史:被盖的 user 换成检查点,其余原样。
        let derived = try SessionLog(id: b, seed: log, header: try await storedHeader(staging, b)).deriveMessages()
        let bodies = derived.filter { $0.role != "system" }.map { message in
            message.content.compactMap { textOfBlock($0) }.joined()
        }
        XCTAssertEqual(bodies, ["检查点:压过的内容", "第一轮", "压完了"])
    }

    // MARK: - 手动压缩段(不包轮;本机数据 0 条)

    func testManualCompactionSegmentHasNoTurn() async throws {
        let root = makeRoot()
        let a = "20261218-080000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("先聊"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("聊好了", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let m = "20261218-080100-dddddd"
        try writeSession(root, id: m, lines: [
            line(m, 0, agentStart(), at(60)),
            line(m, 1, .continuation(.init(from: a, ledgerItems: 3)), at(61)),
            line(m, 2, compactionStartEntry(4), at(62)),
            line(m, 3, compactionSummaryEntry(5, covered: [1], draft: "DRAFT"), at(63)),
            line(m, 4, checkpointItem("手动检查点", seq: 6, covering: [1], summarySeq: 5), at(64)),
            line(m, 5, compactionEndEntry(7), at(65)),
            line(m, 6, sessionEnd(.done), at(66)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[m])
        assertSequence(log, [
            "turn/start", "step/start", "system/message", "user/message", "request/header",
            "request/context", "assistant/message", "step/end", "turn/end",
            "compaction/start", "compaction/summary", "user/message", "compaction/end",
            "session/end-seed",
        ])
        // 手动压缩段不包轮:压缩事件 turn 为 null,收尾行不产生 turn/end。
        if case .compactionStart(let start) = log[9].data {
            XCTAssertNil(start.turn)
        } else {
            XCTFail("第 9 条应是 compaction/start")
        }
        XCTAssertEqual(eventTypes(log).filter { $0 == "turn/end" }.count, 1)
    }

    // MARK: - 收件口:未读旁注与作废

    func testUnreadNoteStaysAndDiscardPair() async throws {
        let root = makeRoot()
        let a = "20261218-090000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, .inboxNote(.init(id: "event:1", slot: .followUp, text: said("留着"), source: .text)), at(1)),
            line(a, 2, userItem(said("在吗"), ledgerSeq: 1), at(2)),
            line(a, 3, requestEntry(2, system: "SYS", tools: [tool]), at(3)),
            line(a, 4, assistantItem("在", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(4)),
            line(a, 5, .inboxNote(.init(id: "event:2", slot: .followUp, text: said("作废我"), source: .text)), at(5)),
            line(a, 6, .inboxDiscard(.init(id: "event:2")), at(6)),
            line(a, 7, sessionEnd(.done), at(7)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[a])
        // 未读旁注转 splice;作废补 insert + remove(canceled) 一对,终态队列里只剩没读的那条。
        let splices = log.compactMap { event -> InboxSplice? in
            if case .agentInboxSpliced(let splice) = event.data { return splice }
            return nil
        }
        XCTAssertEqual(splices.count, 3)
        XCTAssertEqual(splices[0].inserted.first?.id, "event:1")
        XCTAssertEqual(splices[0].start, 0)
        XCTAssertEqual(splices[1].inserted.first?.id, "event:2")
        XCTAssertEqual(splices[2].outcome, .canceled)
        XCTAssertEqual(splices[2].removedCount, 1)
        let state = try foldInbox(log)
        XCTAssertEqual(state.queues.nextTurn.map(\.id), ["event:1"])
    }

    private func foldInbox(_ events: [SessionEvent]) throws -> InboxProjectionState {
        var state = InboxProjectionState()
        let projection = InboxProjection()
        for event in events {
            state = try projection.apply(state, event: event)
        }
        return state
    }

    // MARK: - 观察取舍(幸存一条进历史,其余进插件)与防御性行型

    func testObservationSurvivorAndLooseLineTypes() async throws {
        let root = makeRoot()
        let t = "20261218-100000-eeeeee"
        try writeSession(root, id: t, lines: [
            line(t, 0, taskStart(taskID: "t-1"), at(0)),
            line(t, 1, userItem("〔任务 t-1 · desktop〕\n先看一眼", ledgerSeq: 1), at(1)),
            line(t, 2, observationItem("屏幕一", capturedAt: 10, ledgerSeq: 2, ms: 30), at(2)),
            line(t, 3, requestEntry(3, system: "TSYS", tools: [tool]), at(3)),
            line(t, 4, assistantItem("", calls: [ToolCall(id: "c1", name: "look", arguments: .object([:]))],
                                     ledgerSeq: 4, requestSeq: 3, sentSeqs: [1, 2], runtimeContext: "状态块"), at(4)),
            line(t, 5, toolResultItem(callID: "c1", name: "look", ok: false, detail: "失败", ledgerSeq: 5,
                                      effect: .refused, ms: 9), at(5)),
            line(t, 6, .retry(.init(attempt: 2, waitMs: 300, reason: "按服务端要求等")), at(6)),
            line(t, 7, observationItem("屏幕二", capturedAt: 20, ledgerSeq: 6, ms: 25), at(7)),
            line(t, 8, userItem("〔Webhook · 提醒〕\n该动了", inboxId: "event:5", ledgerSeq: 7), at(8)),
            line(t, 9, requestEntry(8, system: "TSYS", tools: [tool], memoryCatalog: "CAT"), at(9)),
            line(t, 10, assistantItem("最后一步", ledgerSeq: 9, requestSeq: 8, sentSeqs: [1, 4, 5, 6, 7],
                                      model: "task-model", usage: .init(input: 50, output: 5, cachedInput: 10)), at(10)),
            line(t, 11, .utterance(.init(text: said("说了一句"), degraded: false, holdMs: 120, finalizeMs: 400, audio: "utterance-1.wav")), at(11)),
            line(t, 12, .injection(.init(route: "ax", live: true, ok: true)), at(12)),
            line(t, 13, .rewrite(.init(selection: "旧句", instruction: "改一下", output: "新句", ok: true)), at(13)),
            line(t, 14, sessionEnd(.done, taskRun: .init(result: "completed", conclusion: "完成", noticesRead: 1,
                                                         unreadNotices: ["没读的"])), at(14)),
        ])
        let (items, events, staging) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .taskRun)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[t])
        // 幸存观察(最后一条)进历史;更早的观察进插件。
        let observationPlugins = log.filter { event in
            if case .plugin(let record) = event.data { return record.type == "vela/observation" }
            return false
        }
        XCTAssertEqual(observationPlugins.count, 1)
        if case .plugin(let record)? = observationPlugins.first?.data {
            XCTAssertEqual(record.data["text"], .string("屏幕一"))
            XCTAssertEqual(record.data["ms"], .number(30))
        } else {
            XCTFail("被折叠的观察应带 text 与计时")
        }
        let runtimeMessages = log.filter { event in
            if case .userMessage(let message) = event.data { return message.source.kind == "runtime-context" }
            return false
        }
        XCTAssertEqual(runtimeMessages.count, 1)
        // 收尾三件套:task-run-end 插件 + turn/end;memoryCatalog 与状态块进请求尾部插件。
        let tails = log.filter { event in
            if case .plugin(let record) = event.data { return record.type == "vela/request-tail" }
            return false
        }
        XCTAssertTrue(tails.contains { if case .plugin(let r) = $0.data { return r.data["memoryCatalog"] == .string("CAT") }; return false })
        XCTAssertTrue(tails.contains { if case .plugin(let r) = $0.data { return r.data["runtimeContext"] == .string("状态块") }; return false })
        XCTAssertTrue(log.contains { if case .plugin(let r) = $0.data { return r.type == "vela/retry" }; return false })
        XCTAssertTrue(log.contains { if case .plugin(let r) = $0.data { return r.type == "vela/utterance" }; return false })
        XCTAssertTrue(log.contains { if case .plugin(let r) = $0.data { return r.type == "vela/injection" }; return false })
        XCTAssertTrue(log.contains { if case .plugin(let r) = $0.data { return r.type == "vela/rewrite" }; return false })
        // [..., step/end, vela/task-run-end, turn/end, session/end-seed]
        if case .plugin(let taskRunEnd) = log[log.count - 3].data {
            XCTAssertEqual(taskRunEnd.type, "vela/task-run-end")
            XCTAssertEqual(taskRunEnd.data["result"], .string("completed"))
            XCTAssertEqual(taskRunEnd.data["conclusion"], .string("完成"))
        } else {
            XCTFail("任务收尾应是 vela/task-run-end")
        }
        // 事件输入的来源:任务说明(无旁注)→ user;Webhook → vela/event;幸存观察 → runtime-context。
        let sources = log.compactMap { event -> String? in
            if case .userMessage(let message) = event.data { return message.source.kind }
            return nil
        }
        XCTAssertEqual(sources, ["user", "runtime-context", "vela/event"])
        // 会话头:任务档案进 vela.taskRun。
        let header = try await storedHeader(staging, t)
        XCTAssertEqual(header.vela?.kind, "task")
        XCTAssertEqual(header.vela?.taskRun?.taskID, "t-1")
        XCTAssertEqual(header.createdAt, Int64((base.timeIntervalSince1970 * 1000).rounded()))
    }

    // MARK: - 挂钩加话

    func testHookItemSource() async throws {
        let root = makeRoot()
        let a = "20261218-110000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem("挂钩加的话", ledgerSeq: 1, hook: "记忆提醒"), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let (items, events, _) = try await convert(root)
        assertPassed(try XCTUnwrap(items.first))
        let log = try XCTUnwrap(events[a])
        if case .userMessage(let message) = log[3].data {
            XCTAssertEqual(message.source, MessageSource.unknown(kind: "vela/hook",
                                                                 fields: .object(["kind": .string("vela/hook"),
                                                                                  "hook": .string("记忆提醒")])))
        } else {
            XCTFail("第 3 条应是带 hook 来源的 user/message")
        }
    }

    // MARK: - 收尾原因映射

    func testSessionEndOutcomeMapping() async throws {
        let cases: [(outcome: JournalEntry.SessionEnd.Outcome, reason: String?, expect: SessionCore.TurnEndReason)] = [
            (.done, nil, .completed),
            (.empty, nil, .completed),
            (.rewritten, nil, .completed),
            (.denied, nil, .aborted(reason: .user)),
            (.interrupted, nil, .aborted(reason: .user)),
            (.stepLimit, nil, .stepLimit),
            (.stuck, nil, .stuck),
            (.truncated, nil, .maxTokens),
            (.failed, "接口报错", .error(LlmFailure(message: "接口报错", code: "UNKNOWN"))),
        ]
        for (index, entry) in cases.enumerated() {
            let root = makeRoot()
            let id = String(format: "20261218-12%02d00-aaaaaa", index)
            try writeSession(root, id: id, lines: [
                line(id, 0, agentStart(), at(0)),
                line(id, 1, userItem(said("你好"), ledgerSeq: 1), at(1)),
                line(id, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
                line(id, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
                line(id, 4, sessionEnd(entry.outcome, reason: entry.reason), at(4)),
            ])
            let (items, events, _) = try await convert(root)
            XCTAssertEqual(items.count, 1, "\(entry.outcome)")
            assertPassed(try XCTUnwrap(items.first), file: #filePath, line: #line)
            let log = try XCTUnwrap(events[id])
            guard case .turnEnd(let end)? = log.dropLast().last?.data else {
                XCTFail("\(entry.outcome):日志尾应是 turn/end")
                continue
            }
            XCTAssertEqual(end.reason, entry.expect, "\(entry.outcome)")
        }
    }

    // MARK: - 压缩降级路径(被盖清单不连续 → 降级 + 报警,核对不过)

    func testDiscontinuousCoverDegradesAndFailsVerification() async throws {
        let root = makeRoot()
        let a = "20261218-130000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("第一条"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("回复一", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, userItem(said("第二条"), ledgerSeq: 4), at(4)),
            line(a, 5, assistantItem("回复二", ledgerSeq: 5, requestSeq: 2, sentSeqs: [1, 3, 4]), at(5)),
            line(a, 6, compactionStartEntry(6), at(6)),
            // 盖 #1 与 #5,中间夹着 #3(不连续,旧折叠落 #1 处):降级为普通 append,核对不过。
            line(a, 7, compactionSummaryEntry(7, covered: [1, 5], draft: "DRAFT"), at(7)),
            line(a, 8, checkpointItem("跨条检查点", seq: 8, covering: [1, 5], summarySeq: 7), at(8)),
            line(a, 9, compactionEndEntry(9), at(9)),
            line(a, 10, sessionEnd(.done), at(10)),
        ])
        let (items, _, _) = try await convert(root)
        let item = try XCTUnwrap(items.first)
        assertFailed(item, "modelHistory")
        XCTAssertTrue(item.notes.contains { $0.contains("降级") }, "降级要报出来")
    }

    // MARK: - 提交:挪旧、落位、幂等

    func testCommitMovesOldFilesIntoArchive() async throws {
        let root = makeRoot()
        let a = "20261218-140000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("你好"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        // 附件目录随记录文件一起挪。
        try FileManager.default.createDirectory(at: root.appendingPathComponent(a, isDirectory: true),
                                                withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: root.appendingPathComponent(a).appendingPathComponent("utterance-0.wav"))
        let report = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(report.succeeded)
        let fm = FileManager.default
        let archive = root.appendingPathComponent(SessionUpgrade.archiveDirName, isDirectory: true)
        XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent("\(a).jsonl").path))
        XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent(a).appendingPathComponent("utterance-0.wav").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(a).jsonl").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(a, isDirectory: true).path))
        // 幂等:再跑一次,没有剩余旧文件;根下的新格式文件静默跳过,不进警告。
        let again = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertEqual(again.items.count, 0)
        XCTAssertTrue(again.succeeded)
        XCTAssertTrue(again.warnings.isEmpty, "\(again.warnings)")
    }

    // MARK: - 恢复例程:按提交计划清单走(评审 P1-1)

    /// 一本两段的账 + 各自的附件目录,写到 root。
    private func writeTwoSegmentBook(_ root: URL, a: String, b: String) throws {
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("第一段"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        try writeSession(root, id: b, lines: [
            line(b, 0, agentStart(), at(60)),
            line(b, 1, .continuation(.init(from: a, ledgerItems: 3)), at(61)),
            line(b, 2, userItem(said("第二段"), ledgerSeq: 4), at(62)),
            line(b, 3, requestEntry(5, system: "SYS", tools: [tool]), at(63)),
            line(b, 4, assistantItem("好的", ledgerSeq: 6, requestSeq: 5, sentSeqs: [1, 3, 4]), at(64)),
            line(b, 5, sessionEnd(.done), at(65)),
        ])
        for id in [a, b] {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: dir.appendingPathComponent("utterance-0.wav"))
        }
    }

    func testRecoveryFromInterruptedCommitCompletesWithIdenticalResult() async throws {
        // 参照:同一本账完整跑一遍 run(),记下落位的新文件字节。
        let referenceRoot = makeRoot()
        try writeTwoSegmentBook(referenceRoot, a: "20261218-150000-aaaaaa", b: "20261218-150100-bbbbbb")
        let reference = try await SessionUpgrade.run(journalRoot: referenceRoot)
        XCTAssertTrue(reference.succeeded, "\(reference.warnings)")
        let head = "20261218-150100-bbbbbb"
        let older = "20261218-150000-aaaaaa"
        let referenceFile = try Data(contentsOf: referenceRoot.appendingPathComponent("\(head).jsonl"))

        // 中断现场:同一本账,第一个非头段已归档(附件目录先挪、记录后挪),其余在根下,暂存文件与清单在。
        let root = makeRoot()
        try writeTwoSegmentBook(root, a: older, b: head)
        let fm = FileManager.default
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let archive = root.appendingPathComponent(SessionUpgrade.archiveDirName, isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.moveItem(at: root.appendingPathComponent(older, isDirectory: true),
                        to: archive.appendingPathComponent(older, isDirectory: true))
        try fm.moveItem(at: root.appendingPathComponent("\(older).jsonl"),
                        to: archive.appendingPathComponent("\(older).jsonl"))
        try referenceFile.write(to: staging.appendingPathComponent("\(head).jsonl"))
        try SessionUpgradeCommit.writePlan(
            SessionUpgradePlan(sessionID: head, segments: [older, head], verified: true), to: staging)

        let report = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(report.warnings.contains { $0.contains("恢复:补做提交") }, "\(report.warnings)")
        // 旧段全部在归档(记录与附件目录)、新文件在根下。
        for id in [older, head] {
            XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent("\(id).jsonl").path), id)
            XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent(id, isDirectory: true)
                .appendingPathComponent("utterance-0.wav").path), id)
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(id, isDirectory: true).path), id)
        }
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(head).jsonl").path))
        XCTAssertTrue(SessionUpgradeGrouping.looksLikeEventLogFile(root.appendingPathComponent("\(head).jsonl")),
                      "根下的 head 应是落位的新格式文件")
        // 与不中断时逐字节相同。
        let placed = try Data(contentsOf: root.appendingPathComponent("\(head).jsonl"))
        XCTAssertEqual(placed, referenceFile)
        // 暂存与清单清干净。
        XCTAssertFalse(fm.fileExists(atPath: staging.appendingPathComponent("\(head).jsonl").path))
        XCTAssertFalse(fm.fileExists(atPath: staging.appendingPathComponent("\(head)\(UpgradePaths.planSuffix)").path))
        // 幂等:再跑一遍没有剩余旧文件,也没有警告。
        let again = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertEqual(again.items.count, 0)
        XCTAssertTrue(again.succeeded)
        XCTAssertTrue(again.warnings.isEmpty, "\(again.warnings)")
    }

    func testUntrustedStagedFileIsDroppedAndReconverted() async throws {
        // 暂存文件在场但没有可信清单(可能没核对过,或核对没过):删掉,按正常流程重转。
        let root = makeRoot()
        let a = "20261218-150200-cccccc"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("你好"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let fm = FileManager.default
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("未核对过的残留".utf8).write(to: staging.appendingPathComponent("\(a).jsonl"))

        let report = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(report.warnings.contains { $0.contains("没有可信清单") }, "\(report.warnings)")
        XCTAssertTrue(report.succeeded, "按正常流程重转应当通过:\(report.failures.map(\.sessionID))")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(a).jsonl").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(SessionUpgrade.archiveDirName)
            .appendingPathComponent("\(a).jsonl").path))
        XCTAssertFalse(fm.fileExists(atPath: staging.appendingPathComponent("\(a).jsonl").path))
    }

    func testRecoveryMovesOrphanedAttachmentDirectory() async throws {
        // 评审 P2-3 的另一处崩溃窗口:记录已归档、附件目录还在根下。恢复把它补挪进归档,归档里配对。
        let root = makeRoot()
        let a = "20261218-150300-dddddd"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("你好"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let fm = FileManager.default
        let archive = root.appendingPathComponent(SessionUpgrade.archiveDirName, isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        // 记录已归档(挪记录的旧代码崩在挪附件之前);附件目录还在根下。
        try fm.moveItem(at: root.appendingPathComponent("\(a).jsonl"), to: archive.appendingPathComponent("\(a).jsonl"))
        // 附件目录还在根下。
        let attachments = root.appendingPathComponent(a, isDirectory: true)
        try fm.createDirectory(at: attachments, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: attachments.appendingPathComponent("utterance-0.wav"))
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("staged".utf8).write(to: staging.appendingPathComponent("\(a).jsonl"))
        try SessionUpgradeCommit.writePlan(SessionUpgradePlan(sessionID: a, segments: [a], verified: true), to: staging)

        let report = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(report.warnings.contains { $0.contains("恢复:补做提交") }, "\(report.warnings)")
        XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent("\(a).jsonl").path))
        XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent(a, isDirectory: true)
            .appendingPathComponent("utterance-0.wav").path))
        XCTAssertFalse(fm.fileExists(atPath: attachments.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(a).jsonl").path))
    }

    // MARK: - 写清单途中留下的临时文件(复核 P3)

    func testRunRemovesLeftoverPlanTemporaries() async throws {
        let root = makeRoot()
        let fm = FileManager.default
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        // 崩在「临时文件写完、改名之前」留下的东西;外加一份孤儿清单。
        let leftover = staging.appendingPathComponent("20261218-170000-aaaaaa.plan.\(UUID().uuidString).tmp")
        try Data("{}".utf8).write(to: leftover)
        try Data("{}".utf8).write(to: staging.appendingPathComponent("20261218-170000-aaaaaa\(UpgradePaths.planSuffix)"))
        _ = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertFalse(fm.fileExists(atPath: leftover.path))
        XCTAssertFalse(fm.fileExists(atPath: staging.appendingPathComponent("20261218-170000-aaaaaa\(UpgradePaths.planSuffix)").path))
        XCTAssertFalse(fm.fileExists(atPath: staging.path), "清空之后暂存目录不留")
    }

    // MARK: - 瘦身短版(评审 P2-1)

    func testSlimmingReplacementReusesCoveredMessageID() async throws {
        let root = makeRoot()
        let a = "20261218-170000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("看一下"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("", calls: [ToolCall(id: "c1", name: "look", arguments: .object([:]))],
                                     ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, toolResultItem(callID: "c1", name: "look", ok: true, detail: "退出码 0\n一大段输出",
                                      ledgerSeq: 4, effect: .confirmed, ms: 55), at(4)),
            // 瘦身短版:只盖一条、无留底序号;替换事件除 content 外逐字段必须与被盖节点一致。
            line(a, 5, .item(ItemRecord(item: .toolResult(callID: "c1", name: "look",
                                                          result: ToolResult(ok: true, detail: "退出码 0(已瘦身)")),
                                        ms: 55, ledgerSeq: 5,
                                        mark: .replace(firstSeq: 4, lastSeq: 4, anchorSeq: 4))), at(5)),
            line(a, 6, sessionEnd(.done), at(6)),
        ])
        let (items, events, staging) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[a])
        let slimmed = log.first { event in
            if case .toolResult(let data) = event.data, data.message.content.first.map { textOfBlock($0) } == "退出码 0(已瘦身)" { return true }
            return false
        }
        let slimmedEvent = try XCTUnwrap(slimmed, "瘦身后的事件应在日志里")
        let covered = try SessionSeq(8)
        XCTAssertEqual(slimmedEvent.surfaceOp, .replace(startSeq: covered, endSeq: covered))
        // 消息 id 取被盖节点的(assertToolResultRewrite 除 content 外逐字段比较,含 id)。
        if case .toolResult(let data) = slimmedEvent.data {
            XCTAssertEqual(data.message.id, "legacy:\(a):4")
            XCTAssertEqual(data.turn, 1)
            XCTAssertEqual(data.step, 1)
        } else {
            XCTFail("应是 tool/result")
        }
        // 派生历史里被盖结果换成短版。
        let derived = try SessionLog(id: a, seed: log, header: try await storedHeader(staging, a)).deriveMessages()
        let bodies = derived.filter { $0.role != "system" }.map { message in
            message.content.compactMap { textOfBlock($0) }.joined()
        }
        XCTAssertEqual(bodies, [said("看一下"), "", "退出码 0(已瘦身)"])
    }

    // MARK: - 悬空调用的作废替换表达不了(评审 P2-2)

    func testAssistantReplacementFailsWithPlainReason() async throws {
        let root = makeRoot()
        let a = "20261218-180000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("做两件事"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("", calls: [ToolCall(id: "c1", name: "look", arguments: .object([:]))],
                                     ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            // 调用没有结果、后面已夹了别的条目:rebuild 改追加一条 assistant 替换把它们从视图拿掉——
            // assistant/message 禁带 sourceEventSeqs,新格式表达不了,整场明确失败、原样保留。
            line(a, 4, userItem(said("先停"), ledgerSeq: 4), at(4)),
            line(a, 5, sessionEnd(.done), at(5)),
        ])
        let before = try Data(contentsOf: root.appendingPathComponent("\(a).jsonl"))
        let (items, events, _) = try await convert(root)
        let item = try XCTUnwrap(items.first)
        if case .failed(let reason) = item.checks["conversion"] ?? .passed {
            XCTAssertEqual(reason, "崩溃残留的悬空调用在新格式里表达不了,原样保留")
        } else {
            XCTFail("这一场应明确失败:\(item.checks)")
        }
        XCTAssertTrue(items[0].notes.isEmpty || !items[0].notes.contains { $0.contains("转换") })
        XCTAssertNil(events[a], "失败的一场不写暂存")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("\(a).jsonl")), before, "旧文件一个字节不动")
    }

    // MARK: - 坏行计数(评审 P2-4)

    func testBadLinesAreCountedIntoNotesAndWarnings() async throws {
        let root = makeRoot()
        let a = "20261218-190000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("你好"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("好", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        // 在中间塞一行解不开的坏行(原始字节多一行,解码少一行)。
        let file = root.appendingPathComponent("\(a).jsonl")
        var text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        text = lines[0] + "\n corruption \n" + lines.dropFirst().joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: file)
        let (items, _, _) = try await convert(root)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.oldLines, 5, "解码成功的行数")
        XCTAssertTrue(item.notes.contains { $0.contains("读 6 行,坏 1 行") }, "\(item.notes)")
    }

    // MARK: - 按戳复原跳过空文本无调用的回复(评审 P2-5)

    func testRequestsCheckSkipsEmptyRepliesByStamp() async throws {
        let root = makeRoot()
        let a = "20261218-200000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, .inboxNote(.init(id: "event:2", slot: .steer, text: said("继续"), source: .text)), at(1)),
            line(a, 2, userItem(said("你好"), ledgerSeq: 1), at(2)),
            line(a, 3, requestEntry(2, system: "SYS", tools: [tool]), at(3)),
            // 空文本且无调用的回复:旧账照记,新格式派生历史跳过它。
            line(a, 4, assistantItem("", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(4)),
            line(a, 5, userItem(said("继续"), inboxId: "event:2", ledgerSeq: 4), at(5)),
            line(a, 6, requestEntry(5, system: "SYS", tools: [tool]), at(6)),
            line(a, 7, assistantItem("好的", ledgerSeq: 6, requestSeq: 5, sentSeqs: [1, 3, 4]), at(7)),
            line(a, 8, sessionEnd(.done), at(8)),
        ])
        let (items, events, staging) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        XCTAssertTrue(items[0].notes.contains { $0.contains("空文本且无调用的回复") }, "\(items[0].notes)")
        XCTAssertTrue(items[0].notes.contains { $0.contains("按戳复原里跳过的条目") }, "\(items[0].notes)")
        let log = try XCTUnwrap(events[a])
        // 派生历史里没有那条空回复。
        let bodies = (try SessionLog(id: a, seed: log, header: try await storedHeader(staging, a)).deriveMessages())
            .filter { $0.role != "system" }
            .map { message in message.content.compactMap { textOfBlock($0) }.joined() }
        XCTAssertEqual(bodies, [said("你好"), said("继续"), "好的"])
    }

    // MARK: - 检查点正文跨过中间行仍取得到(评审 P3)

    func testCheckpointTextFoundAcrossInterveningLines() async throws {
        let root = makeRoot()
        let a = "20261218-210000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem(said("先聊"), ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("聊好了", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let m = "20261218-210100-dd0000"
        try writeSession(root, id: m, lines: [
            line(m, 0, agentStart(), at(60)),
            line(m, 1, .continuation(.init(from: a, ledgerItems: 3)), at(61)),
            line(m, 2, compactionStartEntry(4), at(62)),
            line(m, 3, compactionSummaryEntry(5, covered: [1], draft: "DRAFT"), at(63)),
            // 留底与检查点之间夹了一行门控裁决:检查点正文仍取得到。
            line(m, 4, .gate(GateDecision(callID: "c9", tool: "look", ruleID: "r9", reason: "需要放行",
                                          outcome: .approved)), at(64)),
            line(m, 5, checkpointItem("手动检查点", seq: 6, covering: [1], summarySeq: 5), at(65)),
            line(m, 6, compactionEndEntry(7), at(66)),
            line(m, 7, sessionEnd(.done), at(67)),
        ])
        let (items, events, _) = try await convert(root)
        XCTAssertEqual(items.count, 1)
        assertPassed(items[0])
        let log = try XCTUnwrap(events[m])
        let types = log.map { $0.type }
        let summaryEvent = try XCTUnwrap(log.first { event in
            if case .compactionSummary = event.data { return true }
            return false
        }, "事件序:\(types.joined(separator: ","))")
        if case .compactionSummary(let summary) = summaryEvent.data {
            XCTAssertEqual(summary.summary.first.map { textOfBlock($0) }, "手动检查点")
        } else {
            XCTFail("应是 compaction/summary")
        }
        if let checkpoint = log.first(where: { event in
            if case .userMessage(let message) = event.data, event.surfaceOp != nil,
               message.content.first.map { textOfBlock($0) } == "手动检查点" { return true }
            return false
        }) {
            XCTAssertEqual(checkpoint.sourceEventSeqs?.count, 3, "start、summary 与被盖节点")
        } else {
            XCTFail("检查点应在日志里:\(types.joined(separator: ","))")
        }
    }

    // MARK: - 确定性(消息 id 与事件序重跑相同)

    func testDeterministicIDsAndEvents() async throws {
        let root = makeRoot()
        let a = "20261218-160000-aaaaaa"
        try writeSession(root, id: a, lines: [
            line(a, 0, agentStart(), at(0)),
            line(a, 1, userItem("〔任务 t-9 · desktop〕\n开始", ledgerSeq: 1), at(1)),
            line(a, 2, requestEntry(2, system: "SYS", tools: [tool]), at(2)),
            line(a, 3, assistantItem("开始", ledgerSeq: 3, requestSeq: 2, sentSeqs: [1]), at(3)),
            line(a, 4, sessionEnd(.done), at(4)),
        ])
        let (items, events, _) = try await convert(root)
        assertPassed(try XCTUnwrap(items.first))
        let log = try XCTUnwrap(events[a])
        // system 在 user 前(DSH 顺序),id 各自带账序号。
        XCTAssertEqual(messageIDs(log), ["legacy:\(a):2", "legacy:\(a):1", "legacy:\(a):3"])
        // 重跑一遍:事件序与消息 id 完全相同。
        let (again, eventsAgain, _) = try await convert(root)
        assertPassed(try XCTUnwrap(again.first))
        XCTAssertEqual(eventTypes(try XCTUnwrap(eventsAgain[a])), eventTypes(log))
        XCTAssertEqual(messageIDs(try XCTUnwrap(eventsAgain[a])), messageIDs(log))
    }

    // MARK: - 提交做到一半

    func testFailedCommitIsReportedAsInterruptedAndSettledLater() async throws {
        let root = makeRoot()
        let older = "20261218-150000-aaaaaa", head = "20261218-150100-bbbbbb"
        try writeTwoSegmentBook(root, a: older, b: head)
        let fm = FileManager.default
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        // 提交第一步就失败(磁盘满这类):核对都过了,这一场在报告里单列成「做到一半」;旧文件一个没动
        let report = try await SessionUpgrade.process(journalRoot: root, stagingRoot: staging,
                                                       archiveDirName: SessionUpgrade.archiveDirName) { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        XCTAssertTrue(report.succeeded, "\(report.warnings)")
        XCTAssertEqual(report.interrupted, [head])
        XCTAssertFalse(report.settled, "没做完的提交要让开关不落,下次启动再跑")
        XCTAssertTrue(report.warnings.contains { $0.contains("提交做到一半") }, "\(report.warnings)")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(head).jsonl").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("\(older).jsonl").path))
        // 下次启动:接着做完,这一轮收尾
        let next = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(next.succeeded, "\(next.warnings)")
        XCTAssertTrue(next.settled, "\(next.warnings)")
        XCTAssertTrue(SessionUpgradeGrouping.looksLikeEventLogFile(root.appendingPathComponent("\(head).jsonl")))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(SessionUpgrade.archiveDirName).appendingPathComponent("\(older).jsonl").path))
    }
}


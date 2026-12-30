import Foundation
import Memory
import RemoteBridgeProto
import Testing
import TestTempRoot
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 任务的每一步从运行器一路走到卡上、手机上:真事件库(落盘、接真抹除器)、真看板、真会话记录,只有模型与工具是假的
@MainActor
@Suite("TaskStepEndToEnd", .timeLimit(.minutes(5)))
struct TaskStepEndToEndTests {
    /// run_script 按剧本回结果
    private struct Scripts: ToolExecuting {
        let results: [String: ToolResult]
        let specs = [ToolSpec(name: "run_script", description: "", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult { results[call.id] ?? .failure("没有剧本") }
    }

    /// 读会话记录的账:读了哪一份、在不在主线程
    private final class ReadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(id: String, onMain: Bool)] = []
        var all: [(id: String, onMain: Bool)] { lock.withLock { entries } }
        func add(_ id: String, onMain: Bool) { lock.withLock { entries.append((id, onMain)) } }
    }

    private struct World {
        let rig: WorkerAgentPoolTests.Rig
        let sessions: AgentSessions
        let database: URL

        @MainActor var card: TaskCard? { rig.board.card(taskID: "t1") }
        @MainActor var steps: [ChatFeed.TaskEntry.Step] { card.map { TaskFeedBridge.entry($0).steps } ?? [] }
    }

    private func call(_ id: String, _ command: String, _ description: String? = nil) -> AssistantMessage {
        let args = ["command": command].merging(description.map { ["description": $0] } ?? [:]) { $1 }
        return AssistantMessage(text: "", calls: [ToolCall(id: id, name: "run_script", args: args)])
    }

    private func world(_ replies: [AssistantMessage], _ results: [String: ToolResult]) async throws -> World {
        let directory = TestTempRoot.url.appendingPathComponent("vela-step-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("events.sqlite")
        let store = try EventStore(url: database, textRedactor: SecretRedactor.redact)
        let sessions = try AgentSessions(root: directory.appendingPathComponent("sessions"), warnings: { _ in },
                                         textRedactor: SecretRedactor.redact)
        let rig = await WorkerAgentPoolTests().makeRig(WorkerAgentPoolTests.Model(replies), store: store,
                                                       tools: Scripts(results: results), sessions: sessions)
        await rig.hub.receive(SourceEvent(id: "d-t1", type: "task.desktop", subject: "t1",
                                          body: .object(["instruction": .string("看看桌面再查网站")])), from: "main")
        return World(rig: rig, sessions: sessions, database: database)
    }

    /// 等第 `count` 步在等放行,放行它;交回那时问的话
    private func approve(_ world: World, step count: Int) async throws -> String {
        try await world.rig.until { world.steps.count == count && !world.rig.approvals.pending.isEmpty }
        let pending = try #require(world.rig.approvals.pending.first)
        world.rig.approvals.answer(requestID: pending.requestID, decision: .allowed, from: .mac)
        return pending.reason
    }

    @Test("一步开始卡上就有这一行(进行中),走完同一行改状态、行数不变;写的是命令或描述,没有「退出码 0」;审批看到的是真实命令")
    func stepsAppearWhenTheyStart() async throws {
        let curl = "curl -sI https://example.test; git push"
        let world = try await world(
            [call("c1", "ls ~/Desktop; git push"), call("c2", curl, "看看网站通不通"), call("c3", "ls /nope; git push"), WorkerAgentPoolTests.say("看完了")],
            ["c1": .success("退出码 0\n截图.png"), "c2": .success("退出码 0\nHTTP/2 200"), "c3": .success("退出码 1\nls: /nope: No such file")])

        #expect(try await approve(world, step: 1).contains("ls ~/Desktop; git push"))
        try await world.rig.until { world.steps.count == 2 }
        #expect(world.steps.map(\.state) == [.ok, .running])
        #expect(world.steps.map(\.line) == ["终端 ls ~/Desktop; git push", "终端 看看网站通不通"])
        #expect(TaskFeedBridge.entry(try #require(world.card)).currentStep?.line == "终端 看看网站通不通")
        // 描述只是模型的说法,审批问的仍是完整的真实命令
        let asked = try await approve(world, step: 2)
        #expect(asked.contains(curl) && !asked.contains("看看网站通不通"))
        _ = try await approve(world, step: 3)
        try await world.rig.until { world.card?.column == .completed }

        #expect(world.steps.map(\.state) == [.ok, .ok, .failed])
        #expect(world.steps.map(\.reason) == [nil, nil, "退出码 1:ls: /nope: No such file"])
        #expect(world.steps.allSatisfy { !$0.line.contains("退出码 0") })
        // 手机上同一份
        let phone = PhoneTaskSource.contractCard(try #require(world.card)).steps
        #expect(phone.map(\.action) == ["终端", "终端", "终端"] && phone.map(\.detail) == ["ls ~/Desktop; git push", "看看网站通不通", "ls /nope; git push"])
        // 点开先看到真实命令,再看到输出
        let journalID = try #require(world.card?.journalID)
        let full = await world.sessions.taskStepResult(sessionID: journalID, callID: "c2")
        #expect(full?.detail == "$ \(curl)\n\n退出码 0\nHTTP/2 200")
        // 从库里重放出来的看板与在跑时的一样
        let replayed = TaskLedger(appSource: BuiltinRoutes.appSource)
        await TaskBoardStartup.run(hub: EventHub(store: try EventStore(url: world.database), routes: BuiltinRoutes.table), board: replayed,
                                   onProblem: { _ in })
        #expect(replayed.card(taskID: "t1")?.steps == world.card?.steps)
    }

    @Test("旧任务(进度事件里没有说明):每一步从会话记录里补出脚本,没跑的、没找到的也分得出;密钥抹掉、跨在截断处也不漏;手机上同一份。反复要只读一次,不在主线程读")
    func oldTaskShowsItsScripts() async throws {
        let secret = "Hunter22abc"
        let straddling = String(repeating: "x", count: ToolActivity.detailLimit - 16) + " password=\(secret); git push"
        let world = try await world(
            [call("c1", "ls ~/Desktop; git push"), call("c2", straddling), call("c3", "rg 没有这个词 ~/Notes"), WorkerAgentPoolTests.say("好了")],
            ["c1": .success("退出码 0\n截图.png"), "c2": .success("退出码 0\n(无输出)"), "c3": .success("退出码 1\n(无输出)")])
        for step in 1...2 { _ = try await approve(world, step: step) }
        try await world.rig.until { world.card?.column == .completed }
        let journalID = try #require(world.card?.journalID)

        // 同一场会话,进度事件换成 2026-12-23 以前的写法:只有工具名与一句结果
        let board = TaskLedger()
        func apply(_ seq: Int, _ type: String, _ body: String) throws {
            try board.apply(TaskBoardEvent(seq: seq, type: type, subject: "old", source: seq == 1 ? "main" : "desktop", recordedAt: Double(seq),
                                           body: Data(body.utf8)))
        }
        try apply(1, "task.desktop", #"{"instruction":"看看桌面"}"#)
        try apply(2, "task.progress", #"{"phase":"start","journalID":"\#(journalID)"}"#)
        for (index, code) in [0, 0, 1].enumerated() {
            try apply(3 + index, "task.progress", #"{"phase":"step","tool":"run_script","note":"退出码 \#(code)","callID":"c\#(index + 1)"}"#)
        }
        try apply(6, "task.completed", #"{"conclusion":"看完了","journalID":"\#(journalID)","noticesRead":0,"noticesUnread":0}"#)

        let reads = ReadLog()
        let backfill = TaskStepBackfill { [sessions = world.sessions] id in
            reads.add(id, onMain: pthread_main_np() != 0)
            return await sessions.taskStepFills(sessionID: id)
        }
        let feed = ChatFeed()
        let signal = ChangeSignal()
        signal.watch(feed.objectWillChange)
        let bridge = TaskFeedBridge(feed: feed, backfill: backfill)
        bridge.start(board: board)
        defer { bridge.stop() }
        #expect(feed.tasks["old"]?.steps.map { ActivityText(step: $0).line } == ["已执行", "已执行", "执行失败"]) // 补之前:只剩动作
        let card = try #require(board.card(taskID: "old"))
        for _ in 1...3 { backfill.request(card) }
        try await signal.until { feed.tasks["old"]?.steps.first?.detail != nil }

        let steps = try #require(feed.tasks["old"]?.steps)
        #expect(steps[0].detail == "ls ~/Desktop; git push" && steps[2].detail == "rg 没有这个词 ~/Notes")
        #expect(steps.map { ActivityText(step: $0).phase } == [.done, .done, .noMatch])
        #expect(steps[1].detail?.count == ToolActivity.detailLimit && steps[1].detail?.hasPrefix("xxx") == true)
        let phone = PhoneTaskSource.contractCard(card, fills: backfill.fills(for: card))
        #expect(phone.steps.map(\.detail) == steps.map(\.explanation) && phone.version == Int64(card.lastEventSeq) + 1)
        let bytes: [UInt8] = try phone.serializedBytes()
        for text in [String(describing: steps), String(decoding: bytes, as: UTF8.self)] { #expect(!text.contains("Hunter") && !text.contains("password=Hun")) }
        backfill.request(card)
        #expect(reads.all.map(\.id) == [journalID] && reads.all.allSatisfy { !$0.onMain })
        #expect(board.card(taskID: "old") == card) // 只在显示时补,看板上的卡没动
    }

    @Test("命令、描述、输出里带密钥:事件库的文件里、卡上、点开的全文、发手机的字节里都没有原文")
    func secretsNeverLeaveTheRunner() async throws {
        let secret = "Hunter22abc"
        // 正好跨在 200 字截断处的密钥:先截后抹会漏出半截
        let straddling = String(repeating: "x", count: ToolActivity.detailLimit - 16) + " password=\(secret); git push"
        let world = try await world(
            [call("c1", "curl -u me -d password=\(secret) https://example.test"), call("c2", "true; git push", "登录,password=\(secret)"),
             call("c3", straddling), WorkerAgentPoolTests.say("好了")],
            ["c1": .success("退出码 0\npassword=\(secret)"), "c2": .failure("password=\(secret) 不对"), "c3": .success("退出码 0\n(无输出)")])
        for step in 1...3 { _ = try await approve(world, step: step) }
        try await world.rig.until { world.card?.column == .completed }

        let card = try #require(world.card)
        #expect(card.steps.count == 3)
        #expect(card.steps.allSatisfy { ($0.detail?.count ?? 0) <= ToolActivity.detailLimit })
        #expect(card.steps[0].detail?.hasPrefix("curl -u me -d") == true) // 抹的是密钥,命令还看得懂
        var seen = [String(describing: TaskFeedBridge.entry(card)), String(describing: card)]
        let bytes: [UInt8] = try PhoneTaskSource.contractCard(card).serializedBytes()
        seen.append(String(decoding: bytes, as: UTF8.self))
        let journalID = try #require(card.journalID)
        for callID in ["c1", "c2", "c3"] {
            seen.append(try #require(await world.sessions.taskStepResult(sessionID: journalID, callID: callID)).detail)
        }
        for suffix in ["", "-wal"] {
            if let raw = try? Data(contentsOf: URL(fileURLWithPath: world.database.path + suffix)) {
                seen.append(String(decoding: raw, as: UTF8.self))
            }
        }
        #expect(seen.count >= 7)
        for text in seen {
            #expect(!text.contains(secret))
            #expect(!text.contains("password=Hun")) // 半截也不行
        }
    }
}

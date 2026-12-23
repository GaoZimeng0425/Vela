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
@Suite("TaskStepEndToEnd", .timeLimit(.minutes(1)))
struct TaskStepEndToEndTests {
    /// run_script 按剧本回结果
    private struct Scripts: ToolExecuting {
        let results: [String: ToolResult]
        let specs = [ToolSpec(name: "run_script", description: "", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult { results[call.id] ?? .failure("没有剧本") }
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
        let curl = "curl -sI https://example.test"
        let world = try await world(
            [call("c1", "ls ~/Desktop"), call("c2", curl, "看看网站通不通"), call("c3", "ls /nope"), WorkerAgentPoolTests.say("看完了")],
            ["c1": .success("退出码 0\n截图.png"), "c2": .success("退出码 0\nHTTP/2 200"), "c3": .success("退出码 1\nls: /nope: No such file")])

        #expect(try await approve(world, step: 1).contains("ls ~/Desktop"))
        try await world.rig.until { world.steps.count == 2 }
        #expect(world.steps.map(\.state) == [.ok, .running])
        #expect(world.steps.map(\.line) == ["终端 ls ~/Desktop", "终端 看看网站通不通"])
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
        #expect(phone.map(\.action) == ["终端", "终端", "终端"] && phone.map(\.detail) == ["ls ~/Desktop", "看看网站通不通", "ls /nope"])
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

    @Test("命令、描述、输出里带密钥:事件库的文件里、卡上、点开的全文、发手机的字节里都没有原文")
    func secretsNeverLeaveTheRunner() async throws {
        let secret = "Hunter22abc"
        // 正好跨在 200 字截断处的密钥:先截后抹会漏出半截
        let straddling = String(repeating: "x", count: ToolActivity.detailLimit - 16) + " password=\(secret)"
        let world = try await world(
            [call("c1", "curl -u me -d password=\(secret) https://example.test"), call("c2", "true", "登录,password=\(secret)"),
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

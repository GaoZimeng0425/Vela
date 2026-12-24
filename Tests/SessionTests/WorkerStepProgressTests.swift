import AgentCore
import Foundation
import SessionCore
import Testing
import TestWaits
@testable import Session

/// 干活 Agent 每一步报上来的进度:开始就报、写清在做什么、没成写原因、密钥不外泄
@MainActor
@Suite("干活 Agent 的步骤进度", .timeLimit(.minutes(1)))
struct WorkerStepProgressTests {
    typealias AssistantMessage = AgentCore.AssistantMessage

    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "清理桌面", triggerSeq: 7, rootSeq: 3)

    /// 按工具名给定结果的假工具
    struct Answers: ToolExecuting {
        let specs = ["run_script", "click", "open_app"].map { ToolSpec(name: $0, description: $0, parameters: []) }
        var results: [String: ToolResult] = [:]
        func execute(_ call: ToolCall) async throws -> ToolResult { results[call.name] ?? .success("好") }
    }

    /// 不问放行、不记放行的门控:这里只看进度
    struct OpenGate: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .pass }
    }

    /// 命令太长这类规则照拦,要问用户的一律放过
    struct SkipAsking: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
            let verdict = RuleTableGateKeeper().verdict(for: call, frontmostBundleID: frontmostBundleID)
            if case .reject = verdict { return verdict }
            return .pass
        }
    }

    private func run(_ replies: [AssistantMessage], tools: Answers = Answers(), gate: any GateKeeping = OpenGate(),
                     sessions: AgentSessions = AgentSessions()) async -> (progress: [WorkerTaskProgress], result: WorkerTaskResult) {
        let runner = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: ControlledModel(replies), tools: tools,
                                       sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil },
                                       landing: { $0 }, gate: gate, sessions: sessions, modelName: "m")
        let log = WorkerAgentRunnerTests.ProgressLog()
        let result = await runner.run(task) { log.all.append($0) }
        return (log.all.filter { if case .started = $0 { false } else { true } }, result)
    }

    @Test("两条命令:一条写命令,一条写模型给的描述;每一步先报开始、再报结束,同一个调用 id")
    func commandAndDescription() async {
        let tools = Answers(results: ["run_script": .success("退出码 0\na.txt")])
        let progress = await run([
            ControlledModel.call("run_script", ["command": "ls ~/Desktop"], id: "c1"),
            ControlledModel.call("run_script", ["command": "curl -sI https://example.com", "description": "查网站通不通"], id: "c2"),
            ControlledModel.say("好了"),
        ], tools: tools).progress
        #expect(progress == [
            .stepStarted(tool: "run_script", detail: "ls ~/Desktop", callID: "c1"),
            .step(tool: "run_script", note: "退出码 0", callID: "c1", detail: "ls ~/Desktop", ok: true),
            .stepStarted(tool: "run_script", detail: "查网站通不通", callID: "c2"),
            .step(tool: "run_script", note: "退出码 0", callID: "c2", detail: "查网站通不通", ok: true),
        ])
    }

    @Test("退出码非 0、命令太长被门控拒:报没成,写原因")
    func failuresCarryReason() async {
        let tools = Answers(results: ["run_script": .success("退出码 1\nls: /nope: No such file or directory")])
        let failed = await run([ControlledModel.call("run_script", ["command": "ls /nope"], id: "c1"), ControlledModel.say("没有")], tools: tools)
        #expect(failed.progress.last == .step(tool: "run_script", note: "退出码 1:ls: /nope: No such file or directory", callID: "c1",
                                              detail: "ls /nope", ok: false))
        let long = String(repeating: "x", count: ScriptCommand.maxCharacters + 1)
        let rejected = await run([ControlledModel.call("run_script", ["command": long], id: "c1"), ControlledModel.say("拆开")],
                                 gate: RuleTableGateKeeper())
        guard case .step(_, let note, _, let detail, let ok)? = rejected.progress.last else { Issue.record("\(rejected.progress)"); return }
        #expect(!ok && note.hasPrefix("未执行:") && note.contains("命令太长")) // 没跑过,不是执行失败
        #expect(detail.count == ToolActivity.detailLimit)
    }

    @Test("只读的查找命令什么都没找到(退出 1、没有输出):不算没成,写「无结果」")
    func nothingFound() async {
        let tools = Answers(results: ["run_script": .success("退出码 1\n(无输出)")])
        let progress = await run([ControlledModel.call("run_script", ["command": "rg 没有这个词 ~/Notes"], id: "c1"), ControlledModel.say("没有")],
                                 tools: tools).progress
        #expect(progress.last == .step(tool: "run_script", note: "无结果", callID: "c1", detail: "rg 没有这个词 ~/Notes", ok: true))
    }

    @Test("旧任务补内容:从会话记录里读出每次调用的说明与结果,与当时报进度是同一份取值;读不出就是空的,不崩")
    func fillsComeFromTheJournal() async throws {
        let secret = "FAKE-SECRET-0123456789"
        let (sessions, root) = try tempSessions("step-fills", textRedactor: { $0.replacingOccurrences(of: secret, with: "[已抹]") })
        defer { try? FileManager.default.removeItem(at: root) }
        let straddling = "echo " + String(repeating: "x", count: 185) + " " + secret + " tail" // 密钥正好跨在第 200 字上
        let long = String(repeating: "x", count: ScriptCommand.maxCharacters + 1)
        let tools = Answers(results: ["run_script": .success("退出码 0\n好")])
        let (progress, result) = await run([
            ControlledModel.call("run_script", ["command": straddling], id: "c1"),
            ControlledModel.call("run_script", ["command": "ls ~/Desktop", "description": "列出桌面"], id: "c2"),
            ControlledModel.call("run_script", ["command": long], id: "c3"), ControlledModel.say("好了"),
        ], tools: tools, gate: SkipAsking(), sessions: sessions)
        let fills = await sessions.taskStepFills(sessionID: try #require(result.journalID))
        var reported: [String: TaskStepFill] = [:]
        for case .step(_, let note, let callID, let detail, let ok) in progress {
            reported[callID] = TaskStepFill(detail: detail, ok: ok, note: note)
        }
        #expect(reported.count == 3 && fills == reported)
        #expect(fills["c1"]?.detail.hasPrefix("echo x") == true && !"\(fills)".contains("FAKE") && !"\(fills)".contains("0123"))
        #expect(fills["c2"]?.detail == "列出桌面" && fills["c3"]?.note.hasPrefix("未执行:") == true)
        for missing in ["没有这一场", "../../etc/passwd", ""] { #expect(await sessions.taskStepFills(sessionID: missing).isEmpty) }
    }

    @Test("一步给了两个会改屏幕的动作:第二个没执行,也报一步,写「未执行」与原因;只报一次")
    func refusedCallIsReported() async {
        let two = AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "open_app", args: ["name": "备忘录"]),
                                                     ToolCall(id: "c2", name: "click", args: ["ref": "e1"])])
        let progress = await run([two, ControlledModel.say("好了")]).progress
        let refused = progress.filter { if case .step(_, _, "c2", _, _) = $0 { true } else { false } }
        guard refused.count == 1, case .step("click", let note, _, _, false) = refused[0] else { Issue.record("\(progress)"); return }
        #expect(note.hasPrefix("未执行"))
        #expect(!progress.contains { if case .stepStarted(_, _, "c2") = $0 { true } else { false } })
    }

    @Test("命令里的密钥:先抹再截,跨在 200 字边界上也漏不出半截;点开那一步同样抹过")
    func secretsAreRedactedBeforeTruncation() async throws {
        let secret = "FAKE-SECRET-0123456789"
        let (sessions, root) = try tempSessions("step-secret", textRedactor: { $0.replacingOccurrences(of: secret, with: "[已抹]") })
        defer { try? FileManager.default.removeItem(at: root) }
        // 密钥正好跨在第 200 字上
        let command = "echo " + String(repeating: "x", count: 185) + " " + secret + " tail"
        let tools = Answers(results: ["run_script": .success("退出码 1\n拿 " + secret + " 登不上")])
        let (progress, result) = await run([ControlledModel.call("run_script", ["command": command], id: "c1"), ControlledModel.say("好了")],
                                           tools: tools, sessions: sessions)
        #expect(progress.count == 2)
        for step in progress {
            #expect(!"\(step)".contains("FAKE") && !"\(step)".contains("0123"))
        }
        let journalID = try #require(result.journalID)
        let detail = try #require(await sessions.taskStepResult(sessionID: journalID, callID: "c1")).detail
        #expect(detail.hasPrefix("$ echo x") && detail.contains("退出码 1") && !detail.contains(secret))
    }

    @Test("点开一步:先是它当时说的那句话(有才写),再是真实命令,再是输出;还没有结果的也看得到命令")
    func detailShowsCommandFirst() async throws {
        let (sessions, root) = try tempSessions("step-detail")
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = Answers(results: ["run_script": .success("退出码 0\na.txt")])
        let result = await run([ControlledModel.call("run_script", ["command": "ls ~/Desktop", "description": "列出桌面"], id: "c1"),
                                ControlledModel.say("好了")], tools: tools, sessions: sessions).result
        let journalID = try #require(result.journalID)
        #expect(await sessions.taskStepResult(sessionID: journalID, callID: "c1")?.detail == "$ ls ~/Desktop\n\n退出码 0\na.txt")

        let call = ToolCall(id: "c1", name: "run_script", args: ["command": "ls ~/Desktop"])
        let spoken = await run([AssistantMessage(text: "先看看桌面上有什么\n", calls: [call]), ControlledModel.say("好了")],
                               tools: tools, sessions: sessions).result
        let record = await sessions.taskStepResult(sessionID: try #require(spoken.journalID), callID: "c1")
        #expect(record == TaskStepRecord(said: "先看看桌面上有什么", input: "$ ls ~/Desktop", output: "退出码 0\na.txt"))
        #expect(record?.detail == "先看看桌面上有什么\n\n$ ls ~/Desktop\n\n退出码 0\na.txt")

        var script = try ChatScript()
        try script.say("用户说:「做」")
        try script.reply(AssistantMessage(text: "", calls: [ToolCall(id: "c9", name: "run_script", args: ["command": "sleep 9"])]), step: 1)
        #expect(AgentSessions.stepDetail(in: script.session.snapshotEvents(), callID: "c9")?.detail.hasPrefix("$ sleep 9") == true)
        #expect(AgentSessions.stepDetail(in: script.session.snapshotEvents(), callID: "没有") == nil)
    }
}

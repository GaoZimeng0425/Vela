import ACPClient
import AgentCore
import Foundation
import SessionCore
import Testing
import TestTempRoot
import TestWaits
@testable import Session

/// 外部 agent(ADR-0072):对面是一个真的子进程——照协议一行一条回话的 shell 脚本
@MainActor
@Suite("外部 agent 的运行器")
struct ExternalAgentRunnerTests {
    /// 对面那个脚本:握手与建会话照答,`prompt` 与 `others` 由各条测试写;收到的每一行记进 log
    private struct Peer {
        let folder: URL
        var log: URL { folder.appendingPathComponent("log") }
        var received: String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

        init(prompt: String, others: String = "") throws {
            folder = TestTempRoot.url.appendingPathComponent("acp-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let script = #"""
            say() { printf '%s\n' "$1"; }
            reply() { say "{\"jsonrpc\":\"2.0\",\"id\":$1,\"result\":$2}"; }
            update() { say "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":$1}}"; }
            text() { update "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"$1\"}}"; }
            abilities='{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"resume":{}}},"_meta":{"steering":{"supported":true}}}'
            choices='[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]'
            ask() { say "{\"jsonrpc\":\"2.0\",\"id\":900,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":$1,\"options\":$choices}}"; }
            end() { reply "$turn" "{\"stopReason\":\"$1\"}"; }
            while IFS= read -r line; do
              printf '%s\n' "$line" >> log
              id=$(printf '%s' "$line" | sed -n 's/^{"id":\([0-9]*\),.*/\1/p')
              case "$line" in
                *'"method":"initialize"'*) reply "$id" "$abilities" ;;
                *'"method":"session/new"'*) reply "$id" '{"sessionId":"s1"}' ;;
                *'"method":"session/resume"'*) reply "$id" '{}' ;;
                *'"method":"session/prompt"'*) turn=$id
                  PROMPT
                  ;;
                OTHERS
              esac
            done
            """#.replacingOccurrences(of: "PROMPT", with: prompt).replacingOccurrences(of: "OTHERS", with: others)
            try script.write(to: folder.appendingPathComponent("peer.sh"), atomically: true, encoding: .utf8)
        }
    }

    private static let command = #"{"toolCallId":"c1","title":"git status","kind":"execute","rawInput":{"command":"git status"}}"#

    private func runner(_ sessions: AgentSessions, approvals: TaskCardApprover = TaskCardApprover(),
                        permissions: PermissionState = PermissionState()) -> ExternalAgentRunner {
        let command = ExternalAgentCommand(name: "opencode", command: "peer", arguments: ["peer.sh"], install: "")
        return ExternalAgentRunner(profile: .opencode, command: command, approvals: approvals, permissions: permissions,
                                   sessions: sessions, version: "1") { _ in ("/bin/sh", ["PATH": "/usr/bin:/bin"]) }
    }

    private func task(_ peer: Peer, resumes: String? = nil) -> WorkerTask {
        WorkerTask(taskID: "t-1", kind: "opencode", instruction: "看看仓库", triggerSeq: 1, rootSeq: 1,
                   round: resumes == nil ? 1 : 2, resumes: resumes, folder: resumes == nil ? peer.folder.path : nil)
    }

    private func answering(_ decision: Approval) -> TaskCardApprover {
        let approvals = TaskCardApprover()
        approvals.onPending = { [weak approvals] card in
            Task { @MainActor in _ = approvals?.answer(requestID: card.requestID, decision: decision, from: .mac) }
        }
        return approvals
    }

    private func finish(_ run: Task<WorkerTaskResult, Never>) async throws -> WorkerTaskResult {
        try #require(await TestWaits.value(run))
    }

    @Test("跑命令要放行:允许后接着做,步骤进卡、对话进会话记录,最后一段话是结论")
    func runsWithApproval() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: """
        text 先看看
        update '{"sessionUpdate":"tool_call","toolCallId":"c1","title":"bash","kind":"execute","status":"pending","rawInput":{"cwd":"/"}}'
        ask '\(Self.command)'
        """, others: #"""
        *'"optionId":"yes"'*)
          output='[{"type":"content","content":{"type":"text","text":"干净"}}]'
          update "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c1\",\"status\":\"completed\",\"content\":$output}"
          text 没有改动
          end end_turn ;;
        """#)
        let worker = runner(sessions, approvals: answering(.allowed))
        var seen: [WorkerTaskProgress] = []
        let result = try await finish(Task { await worker.run(task(peer), notices: []) { seen.append($0) } })

        #expect(result.outcome == .completed(conclusion: "没有改动"))
        #expect(seen == [
            .started(journalID: result.journalID), .stepStarted(tool: "run_script", detail: "git status", callID: "1:c1"),
            .approvalPending, .approvalSettled,
            .step(tool: "run_script", note: "干净", callID: "1:c1", detail: "git status", ok: true),
        ])
        let events = try await sessions.events(of: try #require(result.journalID))
        #expect(events.compactMap { if case .assistantMessage(let reply) = $0.data { reply.message.content.count } else { nil } } == [2, 1])
        #expect(events.contains { if case .turnEnd(let end) = $0.data { end.reason == .completed } else { false } })
    }

    @Test("拒绝:不放行、停下这一轮,交「没放行」的失败")
    func denied() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "ask '\(Self.command)'", others: #"*'"method":"session/cancel"'*) end cancelled ;;"#)
        let worker = runner(sessions, approvals: answering(.denied))
        let result = try await finish(Task { await worker.run(task(peer), notices: []) { _ in } })
        guard case .failed(.approvalDenied, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(!peer.received.contains(#""optionId":"yes""#))
    }

    @Test("捎话:它能插话就插进这一轮;插不进就等这一轮做完接着说", arguments: [true, false])
    func steering(injects: Bool) async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: """
            case "$line" in *只看文档*) text 看了文档; end end_turn ;; esac
            """, others: injects
                ? #"*_session/steering*) reply "$id" '{"outcome":"injected"}'; text 看了文档; end end_turn ;;"#
                : #"*_session/steering*) reply "$id" '{"outcome":"promptRequired"}'; end end_turn ;;"#)
        let worker = runner(sessions)
        let run = Task { await worker.run(task(peer), notices: []) { _ in } }
        #expect(await TestWaits.untilOnMain { peer.received.contains("session/prompt") })
        #expect(worker.steer(taskID: "t-1", WorkerAgentRunner.noticeMessage(id: "event:9", text: "只看文档")))
        let result = try await finish(run)
        #expect(result.outcome == .completed(conclusion: "看了文档"))
        #expect(result.noticesRead == 1 && result.noticesUnread == 0)
        #expect(peer.received.components(separatedBy: "session/prompt").count - 1 == (injects ? 1 : 2))
        #expect(!worker.steer(taskID: "t-1", WorkerAgentRunner.noticeMessage(id: "event:10", text: "晚了")))
    }

    @Test("停止:告诉它取消,子进程收掉,交「已停止」")
    func stops() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "echo $$ > pid", others: #"*'"method":"session/cancel"'*) end cancelled ;;"#)
        let worker = runner(sessions)
        let run = Task { await worker.run(task(peer), notices: []) { _ in } }
        let pidFile = peer.folder.appendingPathComponent("pid")
        let pid = { (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        #expect(await TestWaits.untilOnMain { pid() != nil })
        run.cancel()
        #expect(try await finish(run).outcome == .failed(.stopped, detail: nil))
        #expect(peer.received.contains("session/cancel"))
        let gone = try #require(pid())
        #expect(await TestWaits.untilOnMain { kill(gone, 0) != 0 })
    }

    @Test("收尾:它放到后台、还在同一组里的进程一起收掉")
    func reapsBackground() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "sleep 600 >/dev/null 2>&1 & echo $! > pid; end end_turn")
        let worker = runner(sessions)
        _ = try await finish(Task { await worker.run(task(peer), notices: []) { _ in } })
        let text = try String(contentsOf: peer.folder.appendingPathComponent("pid"), encoding: .utf8)
        let left = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(left, SIGKILL) }
        #expect(await TestWaits.untilOnMain { kill(left, 0) != 0 })
    }

    @Test("停下之后才来问的:自动放行档也不放行")
    func asksAfterStop() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "touch ready", others: """
        *'"method":"session/cancel"'*) ask '\(Self.command)' ;;
        *'"id":900'*) end cancelled ;;
        """)
        let permissions = PermissionState()
        permissions.setMode(.autoApprove)
        let worker = runner(sessions, permissions: permissions)
        let run = Task { await worker.run(task(peer), notices: []) { _ in } }
        let ready = peer.folder.appendingPathComponent("ready").path
        #expect(await TestWaits.untilOnMain { FileManager.default.fileExists(atPath: ready) })
        run.cancel()
        #expect(try await finish(run).outcome == .failed(.stopped, detail: nil))
        #expect(peer.received.contains(#""outcome":"cancelled""#) && !peer.received.contains(#""optionId":"yes""#))
    }

    @Test("接着做:打开它原来那场,只说捎来的话")
    func resumes() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "text 好; end end_turn")
        let worker = runner(sessions)
        let first = try await finish(Task { await worker.run(task(peer), notices: []) { _ in } })
        let journal = try #require(first.journalID)
        #expect(await worker.canResume(journal, taskID: "t-1"))
        try FileManager.default.removeItem(at: peer.log)
        let notice = WorkerAgentRunner.noticeMessage(id: "event:9", text: "再看一遍")
        let second = try await finish(Task { await worker.run(task(peer, resumes: journal), notices: [notice]) { _ in } })
        #expect(second.outcome == .completed(conclusion: "好"))
        #expect(second.journalID == journal)
        #expect(peer.received.contains("session/resume") && !peer.received.contains("session/new"))
        #expect(peer.received.contains("再看一遍") && !peer.received.contains("看看仓库"))
    }

    @Test("它半路退出:交失败,带上它最后说的")
    func dies() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "echo 没有额度了 >&2; exit 1")
        let worker = runner(sessions)
        let result = try await finish(Task { await worker.run(task(peer), notices: []) { _ in } })
        guard case .failed(.error, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail?.contains("没有额度了") == true)
    }

    @Test("只读规划档:根本不拉起它")
    func readOnly() async throws {
        let (sessions, root) = try tempSessions("acp")
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try Peer(prompt: "end end_turn")
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        let worker = runner(sessions, permissions: permissions)
        let result = try await finish(Task { await worker.run(task(peer), notices: []) { _ in } })
        guard case .failed(.error, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(peer.received.isEmpty)
    }

    // MARK: - 放行怎么判

    private func verdict(_ json: String, _ mode: PermissionMode) throws -> ExternalGate.Verdict {
        let call = try #require(JSONValue.parse(json).flatMap(ACPToolCall.init))
        return ExternalGate(agent: "opencode", folder: TestTempRoot.url.path, mode: mode).verdict(on: call)
    }

    private func asks(_ json: String, _ mode: PermissionMode, always: Bool) throws -> Bool {
        if case .ask(_, always) = try verdict(json, mode) { true } else { false }
    }

    @Test("自动放行档:普通命令与目录里的改动不问;高危命令、目录外、删文件、没写清的照问,而且不给「始终允许」")
    func autoApprove() throws {
        #expect(try verdict(Self.command, .autoApprove) == .allow)
        #expect(try verdict(#"{"toolCallId":"1","kind":"edit","locations":[{"path":"src/a.swift"}]}"#, .autoApprove) == .allow)
        for json in [
            #"{"toolCallId":"1","kind":"execute","rawInput":{"command":"rm -rf build"}}"#,
            #"{"toolCallId":"1","kind":"execute","title":"git status"}"#,
            #"{"toolCallId":"1","kind":"edit","locations":[{"path":"src/a.swift"},{"path":"/etc/hosts"}]}"#,
            #"{"toolCallId":"1","kind":"edit","locations":[{"path":"../a.swift"}]}"#,
            #"{"toolCallId":"1","kind":"edit","title":"改点东西"}"#,
            #"{"toolCallId":"1","kind":"edit","locations":[{"path":"a"}],"rawInput":{"patch":"*** Delete File: a"}}"#,
            #"{"toolCallId":"1","kind":"delete","locations":[{"path":"a"}]}"#,
            #"{"toolCallId":"1","kind":"other","title":"github_create_issue"}"#,
        ] {
            #expect(try asks(json, .autoApprove, always: false), "\(json)")
        }
    }

    @Test("自动放行档:交给别的程序去做的命令照问;认不出类别的工具,卡上带参数")
    func handoffAndUnknownTools() throws {
        for command in ["open -a Terminal x.sh", "docker run -v /:/h alpine", "tmux new -d 'ls'"] {
            let json = JSONValue.object(["toolCallId": .string("1"), "kind": .string("execute"),
                                         "rawInput": .object(["command": .string(command)])])
            #expect(try asks(json.encoded(), .autoApprove, always: false), "\(command)")
        }
        let tool = #"{"toolCallId":"1","kind":"other","title":"create_issue","rawInput":{"repo":"a/b"}}"#
        guard case .ask(let reason, false) = try verdict(tool, .standard) else { Issue.record("没问"); return }
        #expect(reason.contains("create_issue") && reason.contains(#""repo":"a/b""#) || reason.contains(#"a\/b"#), "\(reason)")
        // 参数长:截短了照问,不能因为卡上放不下就直接拒
        let long = JSONValue.object(["toolCallId": .string("1"), "kind": .string("other"), "title": .string("create_issue"),
                                     "locations": .array([.object(["path": .string("src/a.swift")])]),
                                     "rawInput": .object(["body": .string(String(repeating: "长", count: 5_000))])])
        guard case .ask(let card, false) = try verdict(long.encoded(), .autoApprove) else { Issue.record("长参数没问"); return }
        #expect(card.contains("create_issue") && card.contains("src/a.swift") && card.contains("只显示开头"), "\(card)")
    }

    @Test("自动放行档:改 Vela 的配置、shell 启动文件这类受保护的,在干活目录里也照问")
    func protectedFiles() throws {
        let gate = ExternalGate(agent: "opencode", folder: FileManager.default.homeDirectoryForCurrentUser.path, mode: .autoApprove)
        for path in [".vela/mcp.json", ".vela/Always-Allow.json", ".vela/plugins/x/plugin.json", ".zshrc", "Library/LaunchAgents/a.plist"] {
            let json = JSONValue.object(["toolCallId": .string("1"), "kind": .string("edit"),
                                         "locations": .array([.object(["path": .string(path)])])])
            let call = try #require(ACPToolCall(json))
            guard case .ask(_, false) = gate.verdict(on: call) else { Issue.record("没问:\(path)"); continue }
        }
    }

    @Test("标准档都问;只读档只放行读与搜;卡上显示不出真样子的直接拒")
    func otherModes() throws {
        #expect(try asks(Self.command, .standard, always: true))
        #expect(try asks(#"{"toolCallId":"1","kind":"execute","rawInput":{"command":"rm -rf build"}}"#, .standard, always: false))
        #expect(try verdict(#"{"toolCallId":"1","kind":"read","locations":[{"path":"a"}]}"#, .readOnly) == .allow)
        guard case .refuse = try verdict(Self.command, .readOnly) else { Issue.record("只读档放过了命令"); return }
        let hidden = #"{"toolCallId":"1","kind":"execute","rawInput":{"command":"ls \u202e"}}"#
        guard case .refuse = try verdict(hidden, .autoApprove) else { Issue.record("放过了藏着字符的命令"); return }
    }
}

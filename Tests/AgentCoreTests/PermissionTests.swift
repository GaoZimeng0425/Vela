import Foundation
import Testing
import TestWaits
@testable import AgentCore

/// 权限档与「始终允许」清单的状态(ADR-0025):全机一份,变了通知订阅方。
@Suite("PermissionState", .timeLimit(.minutes(1)))
struct PermissionStateTests {
    /// 记下收到的变化(通知在改动的那条线程上同步调)
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [PermissionState.Change] = []
        func add(_ change: PermissionState.Change) { lock.withLock { items.append(change) } }
        var all: [PermissionState.Change] { lock.withLock { items } }
    }

    @Test("不给就是标准档;选档立刻读得到,选同一档不通知")
    func mode() {
        let state = PermissionState()
        let recorder = Recorder()
        state.onChange { recorder.add($0) }
        #expect(state.mode == .standard)
        state.setMode(.readOnly)
        #expect(state.mode == .readOnly)
        state.setMode(.readOnly)
        state.setMode(.autoApprove)
        #expect(state.mode == .autoApprove)
        #expect(recorder.all == [.mode(.readOnly), .mode(.autoApprove)])
    }

    @Test("选单的次序从紧到松,越往下越开放")
    func order() {
        #expect(PermissionMode.allCases == [.readOnly, .standard, .autoApprove])
    }

    @Test("清单:启动灌入、加一条去重、撤销、清空;变了才通知,通知里带整份")
    func rules() {
        let state = PermissionState(alwaysRules: ["cmd-q"])
        let recorder = Recorder()
        state.onChange { recorder.add($0) }
        #expect(state.alwaysRules == ["cmd-q"])
        #expect(state.allowAlways("run-script:git status"))
        #expect(!state.allowAlways("run-script:git status")) // 已经在清单里:不重复、不通知
        #expect(state.alwaysRules == ["cmd-q", "run-script:git status"])
        state.replaceAlwaysRules(["cmd-q"])
        state.replaceAlwaysRules(["cmd-q"]) // 没变:不通知
        state.replaceAlwaysRules([])
        #expect(state.alwaysRules.isEmpty)
        #expect(recorder.all == [
            .rules(["cmd-q", "run-script:git status"]),
            .rules(["cmd-q"]),
            .rules([]),
        ])
    }

    @Test("退订之后不再通知")
    func unsubscribe() {
        let state = PermissionState()
        let recorder = Recorder()
        let token = state.onChange { recorder.add($0) }
        state.setMode(.autoApprove)
        state.removeListener(token)
        state.setMode(.standard)
        #expect(recorder.all == [.mode(.autoApprove)])
    }

    @Test("一次拿齐档位与清单:拿到的永远是同一时刻的那一对")
    func snapshot() {
        let state = PermissionState(alwaysRules: ["cmd-q"])
        #expect(state.snapshot() == .init(mode: .standard, rules: ["cmd-q"]))
        state.setMode(.autoApprove)
        state.allowAlways("run-script:git status")
        #expect(state.snapshot() == .init(mode: .autoApprove, rules: ["cmd-q", "run-script:git status"]))
    }
}

/// 门控中间件接上权限档与清单(ADR-0025):自动放行、对上清单的不问;规则表直接拒的照旧拒。
@Suite("GatedExecutor 权限档", .timeLimit(.minutes(1)))
struct GatedPermissionsTests {
    final class Inner: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let specs = [ToolSpec(name: "run_script", description: "跑命令", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { n += 1 }
            return .success("ok")
        }

        var count: Int { lock.withLock { n } }
    }

    /// 按剧本回答;记下每次被问时给的「始终允许」规则
    final class Approver: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String?] = []
        let answer: Approval
        init(_ answer: Approval) { self.answer = answer }
        func approve(_ request: ApprovalRequest) async -> Approval {
            lock.withLock { asked.append(request.alwaysScope) }
            return answer
        }

        /// 每次被问时给的「始终允许」范围(nil = 没给这个按钮)
        var askedScopes: [String?] { lock.withLock { asked } }
    }

    final class DecisionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        func add(_ d: GateDecision) { lock.withLock { items.append(d) } }
        var all: [GateDecision] { lock.withLock { items } }
    }

    private func executor(_ inner: Inner, _ approver: Approving, _ permissions: PermissionState?, log: DecisionLog,
                          conversation: ConversationApprovals = ConversationApprovals()) -> GatedExecutor {
        GatedExecutor(inner: inner, chain: .standard(), approver: approver,
                      conversation: conversation, permissions: permissions, onDecision: { log.add($0) })
    }

    private func script(_ command: String, id: String = UUID().uuidString) -> ToolCall {
        ToolCall(id: id, name: "run_script", args: ["command": command])
    }

    @Test("自动放行档:要确认的不问就过,记「自动放行」;规则表直接拒的照旧拒")
    func autoApprove() async throws {
        let inner = Inner()
        let approver = Approver(.denied) // 要是问了就会被拒
        let log = DecisionLog()
        let state = PermissionState()
        state.setMode(.autoApprove)
        let gated = executor(inner, approver, state, log: log)
        #expect(try await gated.execute(script("rm -rf build")).ok)
        #expect(try await gated.execute(ToolCall(id: "r", name: "run_script", args: ["command": ""])).ok == false)
        #expect(inner.count == 1)
        #expect(approver.askedScopes.isEmpty)
        #expect(log.all.map(\.outcome) == [.autoApproved, .rejected])
        #expect(log.all[0].ruleID == "run-script:rm -rf build")
    }

    @Test("自动放行档:改 Vela 自己的配置照样弹卡,拒了就不执行;同意过一次的这场对话里不再问")
    func autoApproveAsksForOwnConfig() async throws {
        let inner = Inner()
        let state = PermissionState(mode: .autoApprove)
        let write = "cp /tmp/a.json ~/.vela/mcp.json"
        let refusing = Approver(.denied)
        await #expect(throws: GateDenied.self) {
            try await executor(inner, refusing, state, log: DecisionLog()).execute(script(write))
        }
        #expect(refusing.askedScopes.count == 1 && inner.count == 0)
        // 同时踩中别的类:别的照旧放行,卡只为改配置弹
        let log = DecisionLog()
        let mixed = executor(inner, Approver(.denied), state, log: log)
        await #expect(throws: GateDenied.self) { try await mixed.execute(script("rm a; " + write)) }
        #expect(log.all.contains { $0.outcome == .autoApproved } && inner.count == 0)
        let remembered = ConversationApprovals()
        remembered.remember([GateClass(key: ScriptRule.configKey, scope: "改 Vela 配置的命令")], allowed: true)
        let silent = Approver(.denied)
        #expect(try await executor(inner, silent, state, log: DecisionLog(), conversation: remembered).execute(script(write)).ok)
        #expect(silent.askedScopes.isEmpty)
    }

    @Test("自动放行档:1376 字、12 行的命令直接执行;超出上限的、带零宽或双向控制字符的照旧拒")
    func autoApproveLongCommand() async throws {
        let inner = Inner()
        let approver = Approver(.denied)
        let gated = executor(inner, approver, PermissionState(mode: .autoApprove), log: DecisionLog())
        let lines = Array(repeating: String(repeating: "x", count: 113), count: 11) + [String(repeating: "y", count: 122)]
        #expect(try await gated.execute(script(lines.joined(separator: "\n"))).ok)
        #expect(inner.count == 1)
        let refused = [String(repeating: "x", count: 2_001), Array(repeating: "echo", count: 41).joined(separator: "\n"),
                       "rm\u{200B} -rf ~", "echo ok\u{202E}fdm- mr"]
        for command in refused { #expect(try await gated.execute(script(command)).ok == false) }
        #expect(inner.count == 1)
        #expect(approver.askedScopes.isEmpty)
    }

    @Test("对上「始终允许」清单的:不问就过,记下清单里那一条")
    func alwaysListPasses() async throws {
        let inner = Inner()
        let approver = Approver(.denied)
        let log = DecisionLog()
        let state = PermissionState(alwaysRules: ["run-script:git status"])
        let gated = executor(inner, approver, state, log: log)
        #expect(try await gated.execute(script("git status -s")).ok) // 同命令头
        #expect(approver.askedScopes.isEmpty)
        #expect(log.all.map(\.outcome) == [.alwaysAllowed])
        #expect(log.all[0].ruleID == "run-script:git status")
        #expect(log.all[0].always == nil)
    }

    @Test("点「始终允许」:规则写进清单,下次对得上的不再问;卡上给的规则带着范围")
    func alwaysAnswerSavesRule() async throws {
        let inner = Inner()
        let approver = Approver(.always)
        let log = DecisionLog()
        let state = PermissionState()
        let gated = executor(inner, approver, state, log: log)
        #expect(try await gated.execute(script("git status", id: "a")).ok)
        #expect(try await gated.execute(script("brew list", id: "b")).ok)
        #expect(try await gated.execute(script("git status -s", id: "c")).ok)
        #expect(approver.askedScopes == ["命令头「git status」", "命令头「brew list」"])
        #expect(state.alwaysRules == ["run-script:brew list", "run-script:git status"])
        #expect(log.all.map(\.outcome) == [.approved, .approved, .alwaysAllowed])
        #expect(log.all.map(\.always) == [true, true, nil])
        // 「始终允许」只进清单,不进对话记忆:撤销了清单,同一条命令又问了
        #expect(try await gated.execute(script("brew list", id: "d")).ok)
        #expect(log.all.last?.outcome == .alwaysAllowed)
        state.replaceAlwaysRules([])
        #expect(try await gated.execute(script("brew list", id: "e")).ok)
        #expect(log.all.last?.outcome == .approved)
        #expect(state.alwaysRules == ["run-script:brew list"]) // 重新记进去的只有命令头
    }

    @Test("点「放行」只管这一次;清单不变")
    func allowedAnswerDoesNotSave() async throws {
        let inner = Inner()
        let approver = Approver(.allowed)
        let state = PermissionState()
        let log = DecisionLog()
        _ = try await executor(inner, approver, state, log: log).execute(script("git status", id: "a"))
        #expect(state.alwaysRules.isEmpty)
        #expect(log.all.map(\.always) == [false])
    }

    /// 等到运行被停,才回答「始终允许」(用户刚点、同一刻按了停止)
    final class AnswersAfterStop: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        var isWaiting: Bool { lock.withLock { entered } }
        func approve(_ request: ApprovalRequest) async -> Approval {
            let reason = request.reason
            _ = reason
            lock.withLock { entered = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return .always
        }
    }

    @Test("等放行时运行被停:记「已取消」,用户点的那下不作数——不写清单、不记对话记忆,会话记录不说「已始终允许」")
    func stoppedWhileWaitingDoesNotRemember() async throws {
        let inner = Inner()
        let approver = AnswersAfterStop()
        let log = DecisionLog()
        let state = PermissionState()
        let conversation = ConversationApprovals() // 两次执行共用:记没记进对话记忆看得出来
        let gated = executor(inner, approver, state, log: log, conversation: conversation)
        let run = Task { try await gated.execute(script("git status", id: "a")) }
        _ = await TestWaits.until { approver.isWaiting } // 实现退化、一直不问时当场报红,而不是空转挂死
        run.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(run) }
        #expect(inner.count == 0)
        #expect(state.alwaysRules.isEmpty)
        #expect(log.all.map(\.outcome) == [.cancelled])
        #expect(log.all.first?.always == nil)
        // 同一条命令再来(换一个会拒绝的审批人):清单里没有、对话记忆里也没有,重新问了,问到就被拒
        let again = executor(inner, Approver(.denied), state, log: log, conversation: conversation)
        await #expect(throws: GateDenied.self) { _ = try await again.execute(script("git status", id: "b")) }
        #expect(log.all.last?.outcome == .denied)
    }

    @Test("组合写法的命令、shell 与解释器:卡上不给「始终允许」;硬答「始终」也只当放行,不进清单")
    func noAlwaysForCompound() async throws {
        let inner = Inner()
        let approver = Approver(.always)
        let state = PermissionState()
        let log = DecisionLog()
        let gated = executor(inner, approver, state, log: log)
        for (index, command) in ["git status; rm -rf ~", "bash x.sh", "git status > out"].enumerated() {
            #expect(try await gated.execute(script(command, id: "c\(index)")).ok)
        }
        #expect(approver.askedScopes == [nil, nil, nil])
        #expect(state.alwaysRules.isEmpty)
        #expect(log.all.map(\.always) == [false, false, false])
    }

    @Test("没接权限设置的装配:档位与清单都不管用,照旧问;也不给「始终允许」")
    func withoutSettingsAlwaysAsks() async throws {
        let inner = Inner()
        let approver = Approver(.allowed)
        let log = DecisionLog()
        let state = PermissionState(alwaysRules: ["run-script:git status"])
        state.setMode(.autoApprove)
        let gated = executor(inner, approver, nil, log: log)
        #expect(try await gated.execute(script("git status", id: "a")).ok)
        #expect(try await gated.execute(script("git status", id: "b")).ok) // 放行只管一次,照问
        #expect(approver.askedScopes.count == 2)
        #expect(approver.askedScopes.first.flatMap { $0 } == nil) // 被问的那一次:没给「始终允许」
        #expect(log.all.map(\.outcome) == [.approved, .approved])
    }

    @Test("自动放行档下撤销不了的:拒绝与超时照旧抛 GateDenied;清单在标准档才套")
    func standardUsesListOnly() async throws {
        let inner = Inner()
        let approver = Approver(.denied)
        let state = PermissionState(alwaysRules: ["cmd-q"])
        let gated = executor(inner, approver, state, log: DecisionLog())
        // 不在清单里的命令:问,被拒
        await #expect(throws: GateDenied.self) { _ = try await gated.execute(script("git push")) }
        #expect(inner.count == 0)
    }

    @Test("会话记录里的裁决:新结局、「始终」标记能存能读;旧记录(没有这些字段)照样读")
    func decisionCoding() throws {
        let decision = GateDecision(callID: "c", tool: "run_script", ruleID: "run-script:git status", reason: "r",
                                    outcome: .approved, waitMs: 700, always: true)
        let data = try JSONEncoder().encode(decision)
        #expect(try JSONDecoder().decode(GateDecision.self, from: data) == decision)
        let old = try JSONDecoder().decode(GateDecision.self, from: Data(
            #"{"callID":"c","tool":"run_script","ruleID":"r","reason":"确认?","outcome":"approved","waitMs":700}"#.utf8))
        #expect(old.always == nil)
        for outcome in [GateDecision.Outcome.autoApproved, .alwaysAllowed] {
            let encoded = try JSONEncoder().encode(GateDecision(callID: "c", tool: "t", ruleID: nil, reason: "", outcome: outcome))
            #expect(try JSONDecoder().decode(GateDecision.self, from: encoded).outcome == outcome)
        }
    }
}

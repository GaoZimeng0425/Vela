import Foundation
import Testing
@testable import AgentCore

/// 门控(ADR-0008):规则表纯逻辑 + GatedExecutor 中间件(放行/拒绝/会话内记忆/取消)。
@Suite("RuleTableGateKeeper", .timeLimit(.minutes(1)))
struct RuleTableGateKeeperTests {
    let keeper = RuleTableGateKeeper()

    private func verdict(_ name: String, _ args: [String: String], _ bundle: String?) -> Verdict {
        keeper.verdict(for: ToolCall(name: name, args: args), frontmostBundleID: bundle)
    }

    @Test("规则 1:终端类 app 上的回车要 confirm")
    func terminalEnter() {
        let expected = Verdict.confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        #expect(verdict("press_key", ["key": "enter"], "com.apple.Terminal") == expected)
        #expect(verdict("press_key", ["key": "Return"], "dev.zap.Zap") == expected)
    }

    @Test("规则 1 不触发:非终端 app / 非回车 / 无前台信息")
    func terminalEnterNotTriggered() {
        #expect(verdict("press_key", ["key": "enter"], "com.apple.Safari") == .pass)
        #expect(verdict("press_key", ["key": "enter"], nil) == .pass)
        #expect(verdict("press_key", ["key": "cmd+c"], "com.apple.Terminal") == .pass)
    }

    @Test("规则 2:任意 ⌘Q 要 confirm(不挑 app)")
    func cmdQAnywhere() {
        let expected = Verdict.confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?")
        #expect(verdict("press_key", ["key": "cmd+q"], "com.apple.Safari") == expected)
        #expect(verdict("press_key", ["key": "cmd + Q"], nil) == expected)
    }

    @Test("规则 3:run_shortcut 要 confirm(可含 Shell 动作)")
    func runShortcutGated() {
        guard case .confirm(let ruleID, let reason) = verdict("run_shortcut", ["name": "倒计时"], nil) else {
            Issue.record("run_shortcut 应触发 confirm")
            return
        }
        #expect(ruleID == "run-shortcut:倒计时")
        #expect(reason.contains("倒计时"))
    }

    @Test("规则 3:快捷指令各记各的;缺名字、名字带不可见字符或过长的直接拒(ADR-0025)")
    func runShortcutRulePerName() {
        guard case .confirm(let other, _) = verdict("run_shortcut", ["name": "发邮件"], nil),
              case .confirm(let padded, _) = verdict("run_shortcut", ["name": "  倒计时\t"], nil) else {
            Issue.record("run_shortcut 应触发 confirm"); return
        }
        #expect(other != "run-shortcut:倒计时")
        #expect(padded == "run-shortcut:倒计时") // 规则 id 按去掉首尾空白的名字
        #expect(verdict("run_shortcut", [:], nil) == .reject(reason: "run_shortcut 缺少快捷指令名"))
        #expect(verdict("run_shortcut", ["name": "  "], nil) == .reject(reason: "run_shortcut 缺少快捷指令名"))
        for name in ["倒计时\u{202E}x", "倒计时\n", String(repeating: "长", count: 81)] {
            if case .reject = verdict("run_shortcut", ["name": name], nil) {} else { Issue.record("应直接拒:\(name.debugDescription)") }
        }
    }

    @Test("规则 5:run_script 每条命令都要 confirm;放行记忆按命令原文;面板显示完整命令")
    func runScriptGatedPerCommand() {
        let first = verdict("run_script", ["command": "git status"], nil)
        let again = verdict("run_script", ["command": "git status"], "com.apple.Safari")
        let other = verdict("run_script", ["command": "rm -rf build"], nil)
        guard case .confirm(let firstID, let firstReason) = first,
              case .confirm(let againID, _) = again,
              case .confirm(let otherID, let otherReason) = other else {
            Issue.record("run_script 应一律 confirm")
            return
        }
        #expect(firstID == againID)
        #expect(firstID != otherID)
        #expect(firstReason.contains("git status"))
        #expect(otherReason.contains("rm -rf build"))
    }

    @Test("规则 5:放行面板没法完整如实展示的命令直接拒绝(空 / 超长 / 含不可见或双向控制字符),不弹放行",
          arguments: ["   ", String(repeating: "x", count: 2_001), Array(repeating: "echo", count: 41).joined(separator: "\n"),
                      "echo ok\u{202E}fdm- mr", "rm\u{200B} -rf ~"])
    func runScriptRejectsUndisplayable(_ command: String) {
        guard case .reject(let reason) = verdict("run_script", ["command": command], nil) else {
            Issue.record("应直接拒绝:\(command.debugDescription)")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test("规则 5:2000 字、40 行以内的命令弹放行,卡上是全文;超出的直接拒,说明里是现在的上限")
    func runScriptLimits() {
        let everyday = Array(repeating: String(repeating: "x", count: 113), count: 11) + [String(repeating: "y", count: 122)]
        let fits = [everyday.joined(separator: "\n"), String(repeating: "x", count: 2_000), Array(repeating: "echo", count: 40).joined(separator: "\n")]
        #expect(fits[0].count == 1_376)
        for command in fits {
            guard case .confirm(_, let reason) = verdict("run_script", ["command": command], nil) else {
                Issue.record("\(command.count) 字的命令应弹放行"); continue
            }
            #expect(reason == "执行命令?\n\(command)")
        }
        guard case .reject(let tooLong) = verdict("run_script", ["command": String(repeating: "x", count: 2_001)], nil),
              case .reject(let tooManyLines) = verdict("run_script", ["command": Array(repeating: "echo", count: 41).joined(separator: "\n")], nil)
        else { Issue.record("超出上限应直接拒"); return }
        #expect(tooLong.contains("2001 字,上限 2000"))
        #expect(tooManyLines.contains("超过 40 行"))
    }

    @Test("规则 5:命令去首尾空白后再比对与展示(门控与工具同一套解析)")
    func runScriptTrimsCommand() {
        guard case .confirm(let paddedID, let reason) = verdict("run_script", ["command": "  ls -la \n"], nil),
              case .confirm(let plainID, _) = verdict("run_script", ["command": "ls -la"], nil) else {
            Issue.record("应 confirm")
            return
        }
        #expect(paddedID == plainID)
        #expect(reason.hasSuffix("\nls -la"))
        #expect(ScriptCommand.text(of: ToolCall(name: "run_script", args: ["command": "  ls -la \n"])) == "ls -la")
    }

    @Test("规则 1/2 按语义判定:带修饰键的回车、ctrl+m/j/o、各种空白写法都拦(评审 C1 绕过回归)")
    func semanticKeyMatching() {
        let enter = Verdict.confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        for key in ["shift+enter", "cmd+enter", "fn+return", "ctrl+m", "ctrl+j", "ctrl+o", "enter\t", "\u{3000}enter", "enter\u{00A0}"] {
            #expect(verdict("press_key", ["key": key], "com.apple.Terminal") == enter, "\(key)")
        }
        let quit = Verdict.confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?")
        for key in ["cmd+\tq", "cmd+\u{3000}q", "cmd+shift+q", "CMD+Q"] {
            #expect(verdict("press_key", ["key": key], "com.apple.Safari") == quit, "\(key)")
        }
        #expect(verdict("press_key", ["key": "ctrl+m"], "com.apple.Safari") == .pass) // 非终端不拦
        #expect(verdict("press_key", ["key": "q"], "com.apple.Safari") == .pass)
    }

    @Test("终端名单含 Ghostty / Cursor")
    func moreTerminals() {
        #expect(verdict("press_key", ["key": "enter"], "com.mitchellh.ghostty") != .pass)
        #expect(verdict("press_key", ["key": "enter"], "com.todesktop.230313mzl4w4u92") != .pass)
    }

    @Test("规则 4:往终端打带换行的文字 = 按回车(共用 terminal-enter,放行一次同会话都过)")
    func terminalNewlineText() {
        let expected = Verdict.confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        #expect(verdict("type_text", ["text": "ls -la\n"], "com.apple.Terminal") == expected)
        #expect(verdict("type_text", ["text": "a\rb"], "net.kovidgoyal.kitty") == expected)
        #expect(verdict("type_text", ["text": "第一行\n第二行"], "com.apple.Notes") == .pass)
    }

    @Test("其他工具默认直通")
    func defaultPass() {
        #expect(verdict("open_app", ["name": "微信"], nil) == .pass)
        #expect(verdict("type_text", ["text": "rm -rf"], "com.apple.Terminal") == .pass) // 没回车不执行
        #expect(verdict("click", ["ref": "e1"], "com.apple.Terminal") == .pass)
    }
}

@Suite("GatedExecutor", .timeLimit(.minutes(1)))
struct GatedExecutorTests {
    final class Inner: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let specs = [ToolSpec(name: "press_key", description: "按键", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { n += 1 }
            return .success("ok")
        }

        var count: Int { lock.withLock { n } }
    }

    final class ScriptedApprover: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private var scopes: [String?] = []
        let answer: Approval
        init(_ answer: Approval) { self.answer = answer }
        func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval {
            lock.withLock {
                asked.append(reason)
                scopes.append(alwaysRule?.scope)
            }
            return answer
        }

        var reasons: [String] { lock.withLock { asked } }
        /// 每次被问时给的「始终允许」范围(nil = 这次没给这个按钮)
        var alwaysScopes: [String?] { lock.withLock { scopes } }
    }

    struct AlwaysConfirm: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
            .confirm(ruleID: "r", reason: "测试拦截")
        }
    }

    private let call = ToolCall(id: "c", name: "press_key", args: ["key": "enter"])

    @Test("pass:直接执行,不打扰用户")
    func passThrough() async throws {
        let inner = Inner()
        let approver = ScriptedApprover(.allowed)
        let gated = GatedExecutor(inner: inner, gate: RuleTableGateKeeper(), approver: approver) { "com.apple.Safari" }
        #expect(try await gated.execute(call).ok)
        #expect(inner.count == 1)
        #expect(approver.reasons.isEmpty)
        #expect(gated.specs == inner.specs) // 目录原样透传
    }

    @Test("confirm + 放行:执行;同规则本会话只问一次")
    func approveRemembered() async throws {
        let inner = Inner()
        let approver = ScriptedApprover(.allowed)
        let gated = GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }
        _ = try await gated.execute(call)
        _ = try await gated.execute(call)
        #expect(inner.count == 2)
        #expect(approver.reasons == ["测试拦截"])
    }

    @Test("run_script:同一条命令本会话只问一次,换一条命令重问")
    func runScriptApprovalPerCommand() async throws {
        let inner = Inner()
        let approver = ScriptedApprover(.allowed)
        let gated = GatedExecutor(inner: inner, gate: RuleTableGateKeeper(), approver: approver) { nil }
        let ls = ToolCall(name: "run_script", args: ["command": "ls"])
        let pwd = ToolCall(name: "run_script", args: ["command": "pwd"])
        _ = try await gated.execute(ls)
        _ = try await gated.execute(ls)
        _ = try await gated.execute(pwd)
        #expect(inner.count == 3)
        #expect(approver.reasons.count == 2)
    }

    @Test("reject:不问用户、不执行,以失败结果回喂(大脑可以改道)")
    func rejectWithoutAsking() async throws {
        let inner = Inner()
        let approver = ScriptedApprover(.allowed)
        let gated = GatedExecutor(inner: inner, gate: RuleTableGateKeeper(), approver: approver) { nil }
        let result = try await gated.execute(ToolCall(name: "run_script", args: ["command": ""]))
        #expect(!result.ok)
        #expect(inner.count == 0)
        #expect(approver.reasons.isEmpty)
    }

    @Test("confirm + 拒绝:抛 GateDenied,不执行")
    func denyThrows() async {
        let inner = Inner()
        let gated = GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: ScriptedApprover(.denied)) { nil }
        await #expect(throws: GateDenied(reason: "测试拦截")) { _ = try await gated.execute(call) }
        #expect(inner.count == 0)
    }

    @Test("新执行器 = 新会话:放行记忆不跨会话")
    func memoryIsPerExecutor() async throws {
        let approver = ScriptedApprover(.allowed)
        let inner = Inner()
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }.execute(call)
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }.execute(call)
        #expect(approver.reasons.count == 2)
    }

    // MARK: - 放行记忆跨场延续(ADR-0014:隔离单位从「一场会话」改为「一条延续链」)

    @Test("共享记忆:延续链上的新执行器不再重复问已放行过的规则")
    func sharedMemoryCarriesAcrossExecutors() async throws {
        let approver = ScriptedApprover(.allowed)
        let inner = Inner()
        let memory = ApprovalMemory()
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver, frontmostBundleID: { nil }, memory: memory).execute(call)
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver, frontmostBundleID: { nil }, memory: memory).execute(call)
        #expect(inner.count == 2)
        #expect(approver.reasons == ["测试拦截"]) // 只问了一次
    }

    @Test("reset:新对话清链后重新问")
    func resetMakesItAskAgain() async throws {
        let approver = ScriptedApprover(.allowed)
        let inner = Inner()
        let memory = ApprovalMemory()
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver, frontmostBundleID: { nil }, memory: memory).execute(call)
        memory.reset()
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver, frontmostBundleID: { nil }, memory: memory).execute(call)
        #expect(approver.reasons.count == 2)
    }

    @Test("快照与恢复:落盘读回后记忆仍在(重启延续)")
    func snapshotRestoreRoundTrip() async throws {
        let memory = ApprovalMemory()
        memory.grant("terminal-enter")
        let snapshot = memory.snapshot
        let restored = ApprovalMemory()
        restored.replaceAll(snapshot)
        #expect(restored.snapshot == ["terminal-enter"])
    }

    // MARK: - 裁决上报(ADR-0020:会话记录的 gate 行)

    final class DecisionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        func add(_ d: GateDecision) { lock.withLock { items.append(d) } }
        var all: [GateDecision] { lock.withLock { items } }
    }

    @Test("上报:放行 → 记忆直通 → 直接拒;pass 不上报")
    func reportsDecisions() async throws {
        let log = DecisionLog()
        let approver = ScriptedApprover(.allowed)
        let gated = GatedExecutor(
            inner: Inner(), gate: RuleTableGateKeeper(), approver: approver,
            frontmostBundleID: { nil }, onDecision: { log.add($0) })
        let ls = ToolCall(id: "a", name: "run_script", args: ["command": "ls"])
        _ = try await gated.execute(ls)
        _ = try await gated.execute(ls)
        _ = try await gated.execute(ToolCall(id: "b", name: "run_script", args: ["command": ""]))
        _ = try await gated.execute(ToolCall(id: "c", name: "open_app", args: ["name": "备忘录"]))
        #expect(log.all.map(\.callID) == ["a", "a", "b"])
        #expect(log.all.map(\.outcome) == [.approved, .remembered, .rejected])
        #expect(log.all[0].ruleID == "run-script:ls")
        #expect(log.all[2].ruleID == nil)
        #expect(log.all[0].waitMs != nil && log.all[1].waitMs == nil)
    }

    @Test("上报:拒绝放行也上报,随后照常抛 GateDenied")
    func reportsDenial() async {
        let log = DecisionLog()
        let gated = GatedExecutor(
            inner: Inner(), gate: AlwaysConfirm(), approver: ScriptedApprover(.denied),
            frontmostBundleID: { nil }, onDecision: { log.add($0) })
        await #expect(throws: GateDenied.self) { _ = try await gated.execute(call) }
        #expect(log.all.map(\.outcome) == [.denied])
        #expect(log.all.first?.reason == "测试拦截")
    }

    // MARK: - quit_app(关应用要放行;同一应用一条延续链只问一次)

    @Test("quit_app:按应用名要放行,规则 id 带名字;缺名字或名字带换行直接拒")
    func quitAppRule() {
        let gate = RuleTableGateKeeper()
        let quit = ToolCall(name: "quit_app", args: ["name": " WeChat "])
        guard case .confirm(let ruleID, let reason) = gate.verdict(for: quit, frontmostBundleID: nil) else {
            Issue.record("quit_app 应要求放行"); return
        }
        #expect(ruleID == "quit-app:wechat")
        #expect(reason.contains("WeChat"))
        #expect(gate.verdict(for: ToolCall(name: "quit_app", args: [:]), frontmostBundleID: nil) == .reject(reason: "quit_app 缺少应用名"))
        if case .reject = gate.verdict(for: ToolCall(name: "quit_app", args: ["name": "a\nb"]), frontmostBundleID: nil) {} else {
            Issue.record("带换行的名字应直接拒")
        }
        #expect(gate.verdict(for: ToolCall(name: "list_apps", args: [:]), frontmostBundleID: nil) == .pass)
    }
}

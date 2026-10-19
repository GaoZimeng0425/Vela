import Foundation
import Testing
@testable import AgentCore

/// 门控(ADR-0008):规则表纯逻辑 + GatedExecutor 中间件(放行/拒绝/会话内记忆/取消)。
@Suite("RuleTableGateKeeper")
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
        #expect(ruleID == "run-shortcut")
        #expect(reason.contains("倒计时"))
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
        #expect(verdict("press_key", ["key": "ctrl+m"], "com.apple.Safari") == .pass)  // 非终端不拦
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
        #expect(verdict("type_text", ["text": "rm -rf"], "com.apple.Terminal") == .pass)  // 没回车不执行
        #expect(verdict("click", ["ref": "e1"], "com.apple.Terminal") == .pass)
    }
}

@Suite("GatedExecutor")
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
        let answer: Bool
        init(_ answer: Bool) { self.answer = answer }
        func approve(reason: String) async -> Bool {
            lock.withLock { asked.append(reason) }
            return answer
        }
        var reasons: [String] { lock.withLock { asked } }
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
        let approver = ScriptedApprover(true)
        let gated = GatedExecutor(inner: inner, gate: RuleTableGateKeeper(), approver: approver) { "com.apple.Safari" }
        #expect(try await gated.execute(call).ok)
        #expect(inner.count == 1)
        #expect(approver.reasons.isEmpty)
        #expect(gated.specs == inner.specs)  // 目录原样透传
    }

    @Test("confirm + 放行:执行;同规则本会话只问一次")
    func approveRemembered() async throws {
        let inner = Inner()
        let approver = ScriptedApprover(true)
        let gated = GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }
        _ = try await gated.execute(call)
        _ = try await gated.execute(call)
        #expect(inner.count == 2)
        #expect(approver.reasons == ["测试拦截"])
    }

    @Test("confirm + 拒绝:抛 GateDenied,不执行")
    func denyThrows() async {
        let inner = Inner()
        let gated = GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: ScriptedApprover(false)) { nil }
        await #expect(throws: GateDenied(reason: "测试拦截")) { _ = try await gated.execute(call) }
        #expect(inner.count == 0)
    }

    @Test("新执行器 = 新会话:放行记忆不跨会话")
    func memoryIsPerExecutor() async throws {
        let approver = ScriptedApprover(true)
        let inner = Inner()
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }.execute(call)
        _ = try await GatedExecutor(inner: inner, gate: AlwaysConfirm(), approver: approver) { nil }.execute(call)
        #expect(approver.reasons.count == 2)
    }
}

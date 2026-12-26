import Foundation
import Testing
@testable import AgentCore

/// 门控规则 8(ADR-0018 第 5 条):MCP 工具每个都要放行,放行记忆按 server 加工具记;不给「始终允许」(2026-12-17 拍板)。
@Suite("门控:MCP 工具", .timeLimit(.minutes(1)))
struct MCPGateTests {
    let keeper = RuleProbe()

    final class Inner: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let specs = [ToolSpec(name: "mcp__github__create_issue", description: "开 issue", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { n += 1 }
            return .success("ok")
        }

        var count: Int { lock.withLock { n } }
    }

    final class RecordingApprover: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [String] = []
        private var rules: [String?] = []
        let answer: Approval
        init(_ answer: Approval) { self.answer = answer }
        func approve(_ request: ApprovalRequest) async -> Approval {
            lock.withLock {
                reasons.append(request.reason)
                rules.append(request.alwaysScope)
            }
            return answer
        }

        var asked: [String] { lock.withLock { reasons } }
        /// 每次被问时给的「始终允许」范围(nil = 卡上不出这个按钮)
        var alwaysRules: [String?] { lock.withLock { rules } }
    }

    private func verdict(_ name: String, _ arguments: JSONValue) -> Verdict {
        keeper.verdict(for: ToolCall(id: "", name: name, arguments: arguments), frontmostBundleID: nil)
    }

    private func gated(_ inner: Inner, _ approver: RecordingApprover, permissions: PermissionState? = nil) -> GatedExecutor {
        GatedExecutor(inner: inner, chain: .standard(), approver: approver,
                      permissions: permissions)
    }

    @Test("要放行:规则 id 是 server 加工具,卡上是问话加参数原文")
    func confirmsWithArguments() {
        let arguments = JSONValue.object(["title": .string("修登录"), "labels": .array([.string("bug")])])
        guard case .confirm(let ruleID, let reason) = verdict("mcp__github__create_issue", arguments) else {
            Issue.record("没要放行"); return
        }
        #expect(ruleID == "mcp-tool:github/create_issue")
        let lines = reason.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        #expect(lines.first.map(String.init)?.hasPrefix("调用 MCP 工具「github / create_issue」") == true)
        #expect(lines.count == 2)
        #expect(reason.contains("修登录"))
        #expect(reason.contains(#""labels""#))
        #expect(reason.contains("bug"))
    }

    @Test("插件的动作说成让哪个插件做什么,规则 id 照旧")
    func pluginWording() {
        guard case .confirm(let ruleID, let reason) = verdict("mcp__plugin_slack__reply", .object([:])) else {
            Issue.record("没要放行"); return
        }
        #expect(ruleID == "mcp-tool:plugin_slack/reply")
        #expect(reason.hasPrefix("让插件「slack」做「reply」?"))
        let asks = keeper.asks(ToolCall(id: "", name: "mcp__plugin_slack__reply"))
        #expect(asks.map(\.kind.scope) == ["插件「slack」的「reply」"] && asks.first?.always?.key == "mcp-tool:plugin_slack/reply")
    }

    @Test("没有参数:卡上写明空对象")
    func noArguments() {
        guard case .confirm(_, let reason) = verdict("mcp__fs__list", .object([:])) else { Issue.record("没要放行"); return }
        #expect(reason.contains("\n参数:"))
        #expect(reason.contains("{") && reason.contains("}"))
    }

    @Test("始终允许按 server 加工具记:换参数不重问,换工具重问,换 server 重问")
    func ruleIDIgnoresArguments() async throws {
        let inner = Inner()
        let approver = RecordingApprover(.always)
        let gated = gated(inner, approver, permissions: PermissionState())
        _ = try await gated.execute(ToolCall(id: "", name: "mcp__github__create_issue", arguments: .object(["title": .string("a")])))
        _ = try await gated.execute(ToolCall(id: "", name: "mcp__github__create_issue", arguments: .object(["title": .string("b")])))
        _ = try await gated.execute(ToolCall(id: "", name: "mcp__github__list_issues", arguments: .object([:])))
        _ = try await gated.execute(ToolCall(id: "", name: "mcp__gitlab__create_issue", arguments: .object([:])))
        #expect(inner.count == 4)
        #expect(approver.asked.count == 3)
    }

    @Test("删除一类的工具是高危:卡上不出「始终允许」(套了权限设置的也不出)")
    func noAlwaysAllow() async throws {
        let asks = keeper.asks(ToolCall(id: "", name: "mcp__github__delete_repo"))
        #expect(asks.count == 1 && asks.first?.always == nil)
        let inner = Inner()
        let approver = RecordingApprover(.always)
        _ = try await gated(inner, approver, permissions: PermissionState()).execute(ToolCall(id: "", name: "mcp__github__delete_repo"))
        #expect(approver.alwaysRules.count == 1)
        if approver.alwaysRules.count == 1 { #expect(approver.alwaysRules[0] == nil) }
    }

    @Test("自动放行档:不问就过(与其余要放行的动作同一档)")
    func autoApproveMode() async throws {
        let inner = Inner()
        let approver = RecordingApprover(.denied)
        let permissions = PermissionState()
        permissions.setMode(.autoApprove)
        _ = try await gated(inner, approver, permissions: permissions).execute(ToolCall(id: "", name: "mcp__github__create_issue"))
        #expect(inner.count == 1)
        #expect(approver.asked.isEmpty)
    }

    @Test("拒绝:抛 GateDenied,不执行")
    func denyThrows() async {
        let inner = Inner()
        await #expect(throws: GateDenied.self) {
            _ = try await gated(inner, RecordingApprover(.denied)).execute(ToolCall(id: "", name: "mcp__github__create_issue"))
        }
        #expect(inner.count == 0)
    }

    @Test("不收的调用直接拒、不问用户:名字不合规范、参数太长、参数带不可见字符")
    func rejectsWithoutAsking() async throws {
        let tooLong = JSONValue.object(["body": .string(String(repeating: "字", count: 700) + String(repeating: "x", count: 1_400))])
        let hidden = JSONValue.object(["q": .string("a\u{200B}b")])
        let bidi = JSONValue.object(["q": .string("a\u{202E}b")])
        let cases: [(String, JSONValue, String)] = [
            ("mcp__", .object([:]), "不合规范"),
            ("mcp__github", .object([:]), "不合规范"),
            ("mcp__github__", .object([:]), "不合规范"),
            ("mcp____tool", .object([:]), "不合规范"),
            ("mcp__github__create_issue", tooLong, "太长"),
            ("mcp__github__create_issue", hidden, "不可见"),
            ("mcp__github__create_issue", bidi, "不可见"),
        ]
        for (name, arguments, needle) in cases {
            guard case .reject(let reason) = verdict(name, arguments) else { Issue.record("没拒:\(name)"); continue }
            #expect(reason.contains(needle), "\(name) → \(reason)")
        }
        let inner = Inner()
        let approver = RecordingApprover(.allowed)
        let result = try await gated(inner, approver).execute(ToolCall(id: "", name: "mcp__", arguments: .object([:])))
        #expect(!result.ok)
        #expect(inner.count == 0)
        #expect(approver.asked.isEmpty)
    }

    @Test("刚好到上限的参数照旧放行;字符串里的换行、制表按 JSON 转义,不算不可见字符")
    func boundaryArguments() {
        // 带缩进排版后仍在 2000 字之内
        let fits = JSONValue.object(["q": .string(String(repeating: "x", count: 1_980))])
        guard case .confirm = verdict("mcp__s__t", fits) else { Issue.record("没要放行"); return }
        let escaped = JSONValue.object(["q": .string("第一行\n\t第二行")])
        guard case .confirm(_, let reason) = verdict("mcp__s__t", escaped) else { Issue.record("没要放行"); return }
        #expect(reason.contains(#"\n\t"#))
    }

    @Test("参数里的组合 emoji、旗帜、文字间的零宽禁连照旧放行(它们随两边的字符如实显示);单独出现的零宽字符照拒")
    func emojiSequencesPass() {
        func confirm(_ text: String, _ what: String) {
            guard case .confirm(_, let reason) = verdict("mcp__im__send", .object(["text": .string(text)])) else {
                Issue.record("\(what)被拒了"); return
            }
            #expect(reason.contains(text), "卡上要原样显示:\(what)")
        }
        confirm("祝 👨‍👩‍👧 一家好", "家庭 emoji")
        confirm("去 🏴󠁧󠁢󠁳󠁣󠁴󠁿 玩", "旗帜")
        confirm("👩‍❤️‍💋‍👨", "亲吻")
        confirm("\u{0646}\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}", "波斯文里的零宽禁连")

        // 不算连接的照拒:夹在非 emoji 之间、开头、隔着空白、跟着普通字,或是没收尾的 tag 序列
        let refused = ["a\u{200D}b", "\u{200D}a", "👍\u{200D} \u{200D}👍", "1\u{200D}❤️", "a\u{200B}b", "a\u{200C} b",
                       "🏴󠁧󠁢󠁳", "🏴󠁧󠁢󠁳󠁣󠁴󠁿\u{200B}", "x󠁧󠁢󠁳󠁣󠁴󠁿"]
        for text in refused {
            guard case .reject = verdict("mcp__im__send", .object(["text": .string(text)])) else {
                let hex = text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
                Issue.record("没拒:\(hex)")
                continue
            }
        }
    }
}

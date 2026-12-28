import Testing
@testable import AgentCore

/// 往终端与编辑器里打字问不问(ADR-0025 第 9 节第 5 条)
@Suite("审批:往终端打字", .timeLimit(.minutes(1)))
struct ShellApprovalTests {
    private let rule = GateChain(rules: [ScriptRule(sandboxed: false)])

    private func verdict(_ text: String, in bundleID: String) -> Verdict {
        Verdict(rule, ToolCall(name: "type_text", args: ["text": text]), GateScene(bundleID: bundleID))
    }

    @Test("编辑器打字只问踩中高危的,回车照旧问", arguments: ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92"])
    func editors(bundleID: String) {
        #expect(verdict("rm -rf build", in: bundleID) != .pass)
        #expect(verdict("npm install", in: bundleID) == .pass)
        #expect(verdict(String(repeating: "x", count: 5_000), in: bundleID) == .pass)
        let enter = Verdict(GateChain(rules: [TerminalEnterRule()]), ToolCall(name: "press_key", args: ["key": "enter"]),
                            GateScene(bundleID: bundleID))
        #expect(enter != .pass)
    }

    @Test("终端里打得太长不拒:照常问,卡上只给开头并注明")
    func longText() throws {
        let text = "rm -rf build\n" + String(repeating: "echo 1\n", count: 400)
        guard case .confirm(_, let reason) = verdict(text, in: "com.apple.Terminal") else {
            Issue.record("应当问")
            return
        }
        #expect(reason.contains("只显示开头") && reason.count < ScriptCommand.maxCharacters)
        guard case .reject = verdict("rm -rf a\u{202E}b", in: "com.apple.Terminal") else {
            Issue.record("不可见字符照拒")
            return
        }
    }
}

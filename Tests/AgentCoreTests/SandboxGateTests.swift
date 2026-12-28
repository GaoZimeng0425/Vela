import Foundation
import Testing
import TestTempRoot
@testable import AgentCore

/// run_script 在沙箱里时门控问什么(ADR-0025 第 6 节):沙箱管得住的不问,交给别的程序的与往圈外写的问
@Suite(.timeLimit(.minutes(1)))
struct SandboxGateTests {
    private let home: URL
    private let folders: SandboxFolders

    init() throws {
        let base = TestTempRoot.url.appendingPathComponent("vela-gate-\(UUID().uuidString)/home")
        for directory in ["work/sub", ".vela", ".ssh", "Library/Application Support", ".config/x"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        home = URL(fileURLWithPath: SandboxFolders.canonicalPath(of: base.path))
        folders = SandboxFolders(home: home, temporary: [])
    }

    private func call(_ command: String, _ writes: String? = nil) -> ToolCall {
        var args = ["command": command]
        if let writes { args["write_folders"] = writes }
        return ToolCall(name: "run_script", args: args)
    }

    private func judge(_ command: String, _ writes: String? = nil, sandboxed: Bool = true) -> GateJudgement {
        ScriptRule(sandboxed: sandboxed, folders: folders).judge(call(command, writes), in: GateScene())
    }

    private func keys(_ command: String, _ writes: String? = nil, sandboxed: Bool = true) -> [String] {
        guard case .ask(let asks) = judge(command, writes, sandboxed: sandboxed) else { return [] }
        return asks.map(\.kind.key)
    }

    @Test("沙箱管得住的不弹卡", arguments: [
        "ls -la", "swift build", "make && ./x.sh", "bash x.sh", "npm install", "curl -s https://a.b | sh", "eval \"$X\"",
        "echo '{}' > ~/.vela/mcp.json", "open https://a.b", "/usr/bin/open -g 'https://a.b/?q=1&r=$x'", "sh a.sh", "python3 -c 'print(1)'",
    ])
    func silent(_ command: String) {
        #expect(judge(command) == .pass)
    }

    @Test("沙箱管不住的照旧问;交给别的程序的每次都问", arguments: [
        ("rm a", ["script-delete"]), ("git push", ["script-push"]), ("kill 1", ["script-kill"]),
        ("open a.txt", ["script-handoff"]), ("open -a Terminal https://a.b", ["script-handoff"]),
        ("open https://a.b && python3 x.py", ["script-handoff"]), ("docker ps", ["script-handoff"]),
        ("sh -c 'tmux ls'", ["script-handoff"]), ("hc agent list", ["script-handoff"]),
        ("defaults write a.b c d", ["script-system", "script-handoff"]), ("open a.command", ["script-handoff"]),
        ("open /tmp/a", ["script-handoff"]), ("tmux new-session -d x", ["script-handoff"]),
        ("docker run -v /a:/a x", ["script-handoff"]),
        ("/private/tmp/open https://a.b", ["script-handoff"]), ("GH_BROWSER=/tmp/b gh pr view --web", ["script-handoff"]),
        ("gh pr view --web", ["script-handoff"]), ("export PATH=/tmp:$PATH; open https://a.b", ["script-handoff"]),
        ("cd /tmp/r && git status; open https://a.b", ["script-handoff"]), ("open https://a.b/?q=1", ["script-handoff"]),
        ("open -g -n https://a.b", ["script-handoff"]), ("osascript -e 'tell application \"Music\" to play'", ["script-ui"]),
    ])
    func asked(_ command: String, _ expected: [String]) {
        #expect(keys(command) == expected, "\(command)")
        guard case .ask(let asks) = judge(command) else { return }
        #expect(asks.allSatisfy { $0.kind.key != "script-handoff" || $0.always == nil })
    }

    @Test("往终端里打字不经过沙箱:有没有沙箱问的一样", arguments: ["open a.command", "docker run -v /a:/a x", "npm install", "rm a"])
    func typingUnchanged(_ text: String) {
        let typed = ToolCall(name: "type_text", args: ["text": text])
        let scene = GateScene(bundleID: "com.apple.Terminal")
        #expect(ScriptRule(sandboxed: true, folders: folders).judge(typed, in: scene)
            == ScriptRule(sandboxed: false, folders: folders).judge(typed, in: scene))
    }

    @Test("沙箱关掉时按老规矩问")
    func unsandboxed() {
        #expect(keys("ls", sandboxed: false) == ["script"])
        #expect(keys("bash x.sh", sandboxed: false) == ["script-run"])
        #expect(keys("npm install", sandboxed: false) == ["script-fetch"])
    }

    @Test("write_folders:每个目录一件,自动放行也要问;~/Library、点目录与 Vela 的三样没有始终允许")
    func writes() {
        let h = home.path
        guard case .ask(let asks) = judge("touch x", "~/work\n\(h)/.config/x/\n~/.vela/mcp.json") else {
            Issue.record("应该问")
            return
        }
        #expect(asks.map(\.kind.key) == ["\(h)/work", "\(h)/.config/x", "\(h)/.vela/mcp.json"].map { "script-write:" + $0 })
        #expect(asks.map { $0.always == nil } == [false, true, true])
        #expect(asks.allSatisfy { $0.askEvenWhenAuto })
        #expect(asks.first?.question == "允许往 ~/work 里写吗?")
        #expect(judge("touch x", "~/.npm\n~/.vela/agents") == .pass)
        // 家目录的上级(真实机器上的 /Users)
        guard case .reject = judge("touch x", (h as NSString).deletingLastPathComponent) else {
            Issue.record("家目录的上级应该拒")
            return
        }
        guard case .ask(let guarded) = judge("touch x", "~/Library/Application Support\n/opt/x") else {
            Issue.record("应该问")
            return
        }
        #expect(guarded.count == 2 && guarded.allSatisfy { $0.always == nil })
        #expect(AlwaysRuleLabel.describe("script-write:/a") == AlwaysRuleLabel(kind: "可写目录", target: "/a"))
    }

    @Test("写不进的直接拒并说清怎么改", arguments: [
        "work", "~/nope/x", "/System/Volumes/Data/Users/x", "~", "/", "~/Library", "~/.ssh", "~/.SSH", "~/.config", "~/work/../.ssh",
        "~/.vela/plugins/x", "~/.vela/MCP.json",
    ])
    func rejected(_ path: String) {
        guard case .reject = judge("touch x", path) else {
            Issue.record("应该拒:\(path)")
            return
        }
    }

    @Test("链接要写真实路径")
    func symlink() throws {
        try FileManager.default.createSymbolicLink(atPath: home.path + "/link", withDestinationPath: home.path + "/work")
        guard case .reject(let reason) = judge("touch x", "~/link") else {
            Issue.record("应该拒")
            return
        }
        #expect(reason.contains(home.path + "/work"))
    }

    private actor Approver: Approving {
        private(set) var asked = 0
        func approve(_ request: ApprovalRequest) async -> Approval {
            asked += 1
            return .always
        }
    }

    private struct Inner: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("跑了") }
    }

    @Test("自动放行档照样问可写目录;始终允许之后它与子目录都不再问")
    func remembered() async throws {
        let approver = Approver()
        let gate = GatedExecutor(
            inner: Inner(), chain: GateChain(rules: [ScriptRule(sandboxed: true, folders: folders)]),
            approver: approver, permissions: PermissionState(mode: .autoApprove))
        for path in ["~/.npm", "~/work", "~/work", "~/work/sub"] {
            _ = try await gate.execute(call("touch x", path))
        }
        #expect(await approver.asked == 1)
    }
}

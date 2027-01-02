import Testing
@testable import AgentCore

/// 只读规划档的命令门控(ADR-0025 第 11 节);沙箱拦什么见 CommonToolsTests/ReadOnlySandboxTests
@Suite("审批:只读规划档跑命令", .timeLimit(.minutes(5)))
struct ReadOnlyScriptTests {
    private func verdict(_ command: String, folders: String? = nil) -> Verdict {
        var args = ["command": command]
        args["write_folders"] = folders
        return ReadOnlyRun.$isOn.withValue(true) {
            Verdict(GateChain.standard(), ToolCall(name: "run_script", args: args), GateScene())
        }
    }

    private func rejected(_ verdict: Verdict) -> Bool {
        if case .reject(let reason) = verdict { reason.contains("只读规划档") } else { false }
    }

    @Test("看的命令直接过,不问", arguments: ["ls -la", "git status", "grep -rn foo . | wc -l"])
    func reading(command: String) {
        #expect(verdict(command) == .pass)
    }

    @Test("做不成的直接回绝,不弹卡", arguments: [
        "rm -rf build", "git push", "sudo ls", "kill 123", "open https://example.com", "docker ps",
        "osascript -e 'tell application \"Mail\" to send message 1'",
        // 跑代码的:子进程能借 Vela 的辅助功能授权动别的应用,也能自己调 shortcuts
        "python3 stats.py", "python3 -c 'print(1)'", "swift -e 'print(1)'", "bash x.sh", "./x.sh", "npx cowsay", "eval \"$CMD\"",
        "security delete-generic-password -s y", "/usr/bin/security delete-internet-password -s y",
        "ls; security add-generic-password -s y -a z -w w",
    ])
    func harmful(command: String) {
        #expect(rejected(verdict(command)))
    }

    @Test("申请写目录的回绝")
    func folders() {
        #expect(rejected(verdict("ls", folders: "~/work")))
    }

    @Test("读凭据照问")
    func credentials() {
        guard case .confirm = verdict("cat ~/.ssh/id_rsa") else {
            Issue.record("应当问")
            return
        }
    }
}

import Testing
@testable import AgentCore

/// 安全复审补的几条(ADR-0025 第 9 节)
@Suite("审批:安全复审", .timeLimit(.minutes(1)))
struct SecurityReviewTests {
    private let chain = GateChain(rules: [ScriptRule(sandboxed: false)])

    private func asks(_ command: String) -> [GateAsk] {
        guard case .items(let items) = chain.judge(ToolCall(name: "run_script", args: ["command": command]), in: GateScene())
        else { return [] }
        return items
    }

    @Test("踩中高危的命令没有「始终允许」,同一程序只读的那几条盖不住它", arguments: [
        "gh repo delete o/r --yes", "gh pr merge 5", "docker system prune -f", "rm -rf build",
    ])
    func dangerHasNoAlways(_ risky: String) {
        let found = asks(risky)
        #expect(!found.isEmpty && found.allSatisfy { $0.always == nil && $0.kind.key != "script" })
    }

    @Test("open 的几种变体也算抢前台", arguments: [
        "gh pr view 5 --web", "gh repo view --web", "code .", "cursor ~/x", "python3 -m webbrowser https://a.b",
    ])
    func webOpeners(_ command: String) {
        #expect(ScriptCommand.opensInFront(command))
    }

    @Test("不开窗口的不算", arguments: ["gh pr view 5", "code --version", "python3 -m http.server"])
    func notOpeners(_ command: String) {
        #expect(!ScriptCommand.opensInFront(command))
    }

    @Test("合卡问话:前一句以问号结尾就直接接,不再加分号")
    func joinedQuestions() {
        func ask(_ question: String, _ key: String) -> GateAsk {
            GateAsk(ruleID: key, kind: GateClass(key: key, scope: key), question: question)
        }
        #expect(GateChain.card([ask("执行命令?", "a"), ask("这个脚本要用前台", "b")]).reason == "执行命令?这个脚本要用前台")
        #expect(GateChain.card([ask("甲", "a"), ask("乙", "b")]).reason == "甲;乙")
    }
}

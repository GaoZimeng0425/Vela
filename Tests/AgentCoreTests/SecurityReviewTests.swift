import Testing
@testable import AgentCore

/// 安全复审补的几条(ADR-0025 第 9 节)
@Suite("审批:安全复审", .timeLimit(.minutes(1)))
struct SecurityReviewTests {
    private let chain = GateChain(rules: [ScriptRule()])

    private func asks(_ command: String) -> [GateAsk] {
        guard case .items(let items) = chain.judge(ToolCall(name: "run_script", args: ["command": command]), in: GateScene())
        else { return [] }
        return items.map(\.ask)
    }

    @Test("踩中危险类的命令:命令头的「始终允许」盖不住", arguments: [
        ("gh repo view", "gh repo delete o/r --yes"), ("gh pr view", "gh pr merge 5"),
        ("docker system df", "docker system prune -f"),
    ])
    func headDoesNotCoverDanger(granted: String, risky: String) throws {
        let allowed: Set<String> = Set(asks(granted).compactMap(\.always?.key))
        let ask = try #require(asks(risky).first)
        #expect(ask.kind.key != "script", "应当归进危险类:\(risky)")
        #expect(ScriptRule().alwaysMatch(ask, allowed: allowed) == nil)
        if let always = ask.always { #expect(always.key == "run-script:" + risky) }
    }

    @Test("危险命令能给「始终允许」时只给这一条原文")
    func dangerOffersOnlyWholeCommand() throws {
        let whole = try #require(asks("rm -rf build").first?.always)
        #expect(whole.key == "run-script:rm -rf build" && whole.scope == "这一条命令「rm -rf build」")
        #expect(asks("gh repo delete o/r --yes").allSatisfy { $0.always == nil })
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

import Foundation
import Testing
@testable import AgentCore

/// 一步工具给人看的说法:动作名、说明、成没成(对话窗口、任务卡、手机共用这一份取值)
@Suite("ToolActivity", .timeLimit(.minutes(1)))
struct ToolActivityTests {
    private func call(_ name: String, _ args: [String: String]) -> ToolCall { ToolCall(id: "c", name: name, args: args) }

    @Test("动作名是人话,认得的工具不露内部名;认不出的(MCP)叫「调用工具」", arguments: [
        ("run_script", "终端"), ("open_app", "打开应用"), ("look", "看屏幕"), ("click", "点击"), ("type_text", "打字"),
        ("search_history", "翻记录"), ("dispatch_task", "派活"), ("mcp__pulse__create_note", "调用工具"), ("没见过的", "调用工具"),
    ])
    func actions(tool: String, action: String) {
        #expect(ToolActivity.action(of: tool) == action)
    }

    @Test("说明:先取模型写的描述,没有才取命令或目标")
    func detailPrefersDescription() {
        #expect(ToolActivity.detail(of: call("run_script", ["command": "ls ~/Desktop"])) == "ls ~/Desktop")
        #expect(ToolActivity.detail(of: call("run_script", ["command": "curl -s https://example.com", "description": "查网站通不通"])) == "查网站通不通")
        #expect(ToolActivity.detail(of: call("run_script", ["command": "ls", "description": "  \n"])) == "ls")
        #expect(ToolActivity.detail(of: call("open_app", ["name": "备忘录"])) == "备忘录")
        #expect(ToolActivity.detail(of: call("type_text", ["text": "周报", "ref": "e12"])) == "周报")
        #expect(ToolActivity.detail(of: call("read_image", ["file": "~/Pictures/发票.png", "question": "多少钱"])) == "发票.png")
        #expect(ToolActivity.detail(of: call("search_history", ["query": "上周的会"])) == "上周的会")
        #expect(ToolActivity.detail(of: call("dispatch_task", ["kind": "desktop", "instruction": "清理桌面"])) == "清理桌面")
        #expect(ToolActivity.detail(of: call("mcp__pulse__create_note", ["title": "周报", "zone": "a"])) == "周报")
    }

    @Test("都没有才用工具名:认得的工具动作名已经说清了,留空;认不出的写「server / 工具」")
    func detailFallsBackToToolName() {
        #expect(ToolActivity.detail(of: call("click", ["ref": "e12"])) == "")
        #expect(ToolActivity.detail(of: call("mcp__pulse__list_notes", ["limit": "3"])) == "pulse / list_notes")
        #expect(ToolActivity.detail(of: call("没见过的", [:])) == "没见过的")
    }

    @Test("一行:空白与换行并成一个空格,连省略号最多 200 字")
    func line() {
        #expect(ToolActivity.line("  a\n\n b\tc ") == "a b c")
        let long = ToolActivity.line(String(repeating: "字", count: 500))
        #expect(long.count == ToolActivity.detailLimit && long.hasSuffix("…"))
        #expect(ToolActivity.line(String(repeating: "字", count: 200)).count == 200)
    }

    @Test("成没成:命令退出码非 0 也算没成,写退出码与输出最后一行;成了的照旧是结果第一行")
    func outcomes() {
        func outcome(_ tool: String, _ result: ToolResult) -> [String] {
            let outcome = ToolActivity.outcome(of: tool, result)
            return [outcome.ok ? "成" : "没成", outcome.note]
        }
        #expect(outcome("run_script", .success("退出码 0\na.txt")) == ["成", "退出码 0"])
        #expect(outcome("run_script", .success("退出码 2\nls: 开头\nls: /nope: No such file or directory\n"))
            == ["没成", "退出码 2:ls: /nope: No such file or directory"])
        #expect(outcome("wait_script", .success("退出码 1\n(无输出)")) == ["没成", "退出码 1"])
        #expect(outcome("run_script", .success("退出码 1\n写不进\n(注:输出里有 operation not permitted,可能是沙箱拦的)")) == ["没成", "退出码 1:写不进"])
        #expect(outcome("look", .success("退出码 1 的窗口")) == ["成", "退出码 1 的窗口"])
        #expect(outcome("click", .failure("找不到这个控件\n再看一眼")) == ["没成", "失败:找不到这个控件"])
        #expect(outcome("click", ToolResult(effect: .refused, detail: "未执行:一步只做一个动作")) == ["没成", "未执行:一步只做一个动作"])
    }

    @Test("退出码那一行的写法与认法是一对")
    func exitLine() {
        #expect(ScriptExit.code(in: ScriptExit.line(3) + "\n输出") == 3)
        #expect(ScriptExit.code(in: "退出码 0") == 0)
        #expect(ScriptExit.code(in: "没有退出码 3") == nil && ScriptExit.code(in: "退出码 x") == nil)
    }

    @Test("点开看到的是真实命令,不是描述;MCP 看到参数原文;没参数的不写")
    func input() throws {
        #expect(ToolActivity.input(of: call("run_script", ["command": "ls -la\npwd", "description": "看看有什么"])) == "$ ls -la\npwd")
        #expect(ToolActivity.input(of: call("open_app", ["name": "备忘录"])) == "备忘录")
        #expect(try #require(ToolActivity.input(of: call("mcp__pulse__create_note", ["title": "周报"]))).contains("周报"))
        #expect(ToolActivity.input(of: call("click", ["ref": "e12"])) == nil)
    }

    @Test("审批卡上问的还是完整的真实命令:描述不上卡,也不改放行记忆认的那条命令")
    func gateIgnoresDescription() {
        let command = "rm -rf ~/Downloads/旧截图"
        let plain = RuleTableGateKeeper().verdict(for: call("run_script", ["command": command]), frontmostBundleID: nil)
        let described = RuleTableGateKeeper().verdict(for: call("run_script", ["command": command, "description": "看看下载目录"]),
                                                      frontmostBundleID: nil)
        #expect(plain == described)
        guard case .confirm(let ruleID, let reason) = described else { Issue.record("\(described)"); return }
        #expect(reason == "执行命令?\n" + command && ruleID.hasSuffix(command))
    }
}

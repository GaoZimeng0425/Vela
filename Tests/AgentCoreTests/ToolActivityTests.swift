import Foundation
import Testing
@testable import AgentCore

/// 一步工具给人看的说法:动作名、说明、走到哪了(对话窗口、任务卡、手机共用这一份取值)
@Suite("ToolActivity", .timeLimit(.minutes(5)))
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

    @Test("动作两态加两种没做成:在跑「正在…」,走完「已…」,出错「…失败」,没跑就被拦下「未执行」;认不出的写「server / 工具」", arguments: [
        ("run_script", ["正在执行", "已执行", "执行失败", "未执行"]),
        ("open_app", ["正在打开应用", "已打开应用", "打开应用失败", "未执行 打开应用"]),
        ("look", ["正在看屏幕", "已看屏幕", "看屏幕失败", "未执行 看屏幕"]),
        ("click", ["正在点击", "已点击", "点击失败", "未执行 点击"]),
        ("search_history", ["正在翻记录", "已翻记录", "翻记录失败", "未执行 翻记录"]),
        ("run_shortcut", ["正在运行快捷指令", "已运行快捷指令", "运行快捷指令失败", "未执行 运行快捷指令"]),
        ("mcp__pulse__create_note", ["正在调用 pulse / create_note", "已调用 pulse / create_note", "调用失败 pulse / create_note",
                                     "未执行 调用 pulse / create_note"]),
        ("send_event/box.react", ["正在调用 box / react", "已调用 box / react", "调用失败 box / react", "未执行 调用 box / react"]),
        ("没见过的", ["正在调用 没见过的", "已调用 没见过的", "调用失败 没见过的", "未执行 调用 没见过的"]),
    ])
    func phrases(tool: String, expected: [String]) {
        #expect([ToolPhase.running, .done, .failed, .refused].map { ToolActivity.phrase(of: tool, $0) } == expected)
        #expect(ToolActivity.phrase(of: tool, .noMatch) == expected[1]) // 「无结果」写在行尾,行首照旧是「已…」
    }

    private func outcome(_ tool: String, _ result: ToolResult, command: String = "", rejected: Bool = false) -> [String] {
        let outcome = ToolActivity.outcome(of: call(tool, ["command": command]), result, rejected: rejected)
        return ["\(ToolActivity.phase(ok: outcome.ok, note: outcome.note))", outcome.note]
    }

    @Test("发给插件的事:任务卡与运行记录上写「插件 / 动作」,展开的是那几个参数;写得不对的照工具名")
    func pluginEvents() {
        let sent = ToolCall(id: "c", name: EventTools.send,
                            arguments: .object(["event": .string("slack.reply"), "arguments": .object(["text": .string("好")])]))
        #expect(ToolActivity.name(of: sent) == "send_event/slack.reply")
        #expect(ToolActivity.detail(of: sent) == "好")
        #expect(ToolActivity.input(of: sent)?.contains("好") == true && ToolActivity.input(of: sent)?.contains("slack.reply") == false)
        let bare = call(EventTools.send, ["event": "slack.ping"])
        #expect(ToolActivity.detail(of: bare) == "slack / ping" && ToolActivity.input(of: bare) == nil)
        #expect(ToolActivity.name(of: call(EventTools.send, ["event": "nope"])) == EventTools.send)
        #expect(ToolActivity.action(of: EventTools.send) == "发事件" && ToolActivity.action(of: EventTools.list) == "查事件")
    }

    @Test("走到哪了:命令退出码非 0 算失败,写退出码与输出最后一行;成了的照旧是结果第一行")
    func outcomes() {
        #expect(outcome("run_script", .success("退出码 0\na.txt")) == ["done", "退出码 0"])
        #expect(outcome("run_script", .success("退出码 2\nls: 开头\nls: /nope: No such file or directory\n"))
            == ["failed", "退出码 2:ls: /nope: No such file or directory"])
        #expect(outcome("wait_script", .success("退出码 1\n(无输出)")) == ["failed", "退出码 1"])
        #expect(outcome("run_script", .success("退出码 1\n写不进\n(注:输出里有 operation not permitted,可能是沙箱拦的)")) == ["failed", "退出码 1:写不进"])
        #expect(outcome("look", .success("退出码 1 的窗口")) == ["done", "退出码 1 的窗口"])
        #expect(outcome("click", .failure("找不到这个控件\n再看一眼")) == ["failed", "失败:找不到这个控件"])
        #expect(outcome("run_script", ToolResult(ok: false, detail: "超时:30s 内没结束", effect: .uncertain)) == ["failed", "失败:超时:30s 内没结束"])
    }

    @Test("没跑就被拦下的都算「未执行」,原因写清:循环拦的、挂钩拦的、前台守卫拦的、门控规则拒的、用户拒绝的")
    func refusals() {
        #expect(outcome("click", ToolResult(effect: .refused, detail: "未执行:一步只做一个动作")) == ["refused", "未执行:一步只做一个动作"])
        #expect(outcome("run_script", ToolResult(effect: .refused, detail: "挂钩不让跑")) == ["refused", "未执行:挂钩不让跑"])
        #expect(outcome("click", ToolResult(effect: .refused, detail: "你还在操作,这一步没有执行——停手后再试"))
            == ["refused", "未执行:你还在操作,这一步没有执行——停手后再试"])
        #expect(outcome("run_script", .failure("命令太长(437 字,上限 400)"), rejected: true) == ["refused", "未执行:命令太长(437 字,上限 400)"])
        #expect(outcome("run_script", .failure("已取消:放行被拒——执行命令?")) == ["refused", "未执行:已取消:放行被拒——执行命令?"])
        #expect(ToolActivity.phase(ok: false, note: "放行被拒") == .refused) // 任务收尾时看板给在等放行的那一步写的
        #expect(ToolActivity.phase(ok: false, note: "已停止") == .failed && ToolActivity.phase(ok: false, note: "") == .failed)
    }

    @Test("只读的查找命令没找到(退出码 1、没有输出)是「无结果」,不是失败", arguments: [
        "rg -il DSH ~/Documents ~/Learn", "grep -r 'a|b' .", "git grep TODO", "rg foo ~/x 2>/dev/null", "ls -d ~/Documents/*/ | grep -i dsh",
        "find ~ -iname \"*dsh*\" | grep -v node_modules", "/usr/bin/grep x a.txt",
    ])
    func nothingFound(command: String) {
        #expect(outcome("run_script", .success("退出码 1\n(无输出)"), command: command) == ["noMatch", "无结果"])
        // 有输出(报错)、别的退出码:照旧算失败
        #expect(outcome("run_script", .success("退出码 2\n(无输出)"), command: command) == ["failed", "退出码 2"])
        #expect(outcome("run_script", .success("退出码 1\nrg: 没有这个目录"), command: command) == ["failed", "退出码 1:rg: 没有这个目录"])
    }

    @Test("判不准的一律按失败:不是查找命令、接了别的命令、前面几段会改东西、藏了前面几段的报错", arguments: [
        "test -f a.txt", "rg foo; false", "rg foo && make", "make | grep error", "find . -name x -delete | grep y", "cat a 2>/dev/null | grep x",
        "echo $(rm a) | grep b", "grep x a > b", "grep x \"$(rm a)\"", "rg", "rg foo | sort", "xargs grep x",
    ])
    func unsureIsFailure(command: String) {
        #expect(outcome("run_script", .success("退出码 1\n(无输出)"), command: command) == ["failed", "退出码 1"])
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

    @Test("同一个工具:带要捎的话叫「捎话」,否则叫「派活」")
    func noticeIsNotDispatch() {
        let notice = call("dispatch_task", ["task_id": "t-1", "notice": "表在桌面上"])
        #expect(ToolActivity.action(of: ToolActivity.name(of: notice)) == "捎话")
        #expect(ToolActivity.detail(of: notice) == "表在桌面上" && ToolActivity.input(of: notice) == "表在桌面上")
        let dispatch = call("dispatch_task", ["kind": "desktop", "instruction": "整理截图"])
        #expect(ToolActivity.action(of: ToolActivity.name(of: dispatch)) == "派活")
        #expect(ToolActivity.detail(of: dispatch) == "整理截图")
        // 分派活与捎话看的是有没有 task_id(与工具自己一致):派活多填了 notice 的还是派活
        let extra = call("dispatch_task", ["kind": "desktop", "instruction": "把旧备份全删掉", "notice": "问一声进度"])
        #expect(ToolActivity.name(of: extra) == "dispatch_task" && ToolActivity.detail(of: extra) == "把旧备份全删掉")
    }

    @Test("审批卡上问的还是完整的真实命令:描述不上卡,也不改放行记忆认的那条命令")
    func gateIgnoresDescription() {
        let command = "rm -rf ~/Downloads/旧截图"
        let plain = RuleProbe().verdict(for: call("run_script", ["command": command]), frontmostBundleID: nil)
        let described = RuleProbe().verdict(for: call("run_script", ["command": command, "description": "看看下载目录"]),
                                            frontmostBundleID: nil)
        #expect(plain == described)
        guard case .confirm(let ruleID, let reason) = described else { Issue.record("\(described)"); return }
        #expect(reason.hasPrefix("执行命令?") && reason.hasSuffix("\n" + command) && ruleID.hasSuffix(command))
    }
}

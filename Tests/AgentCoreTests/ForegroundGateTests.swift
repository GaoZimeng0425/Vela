import Foundation
import Testing
@testable import AgentCore

/// 要前台的判定、放行规则与脚本要不要前台(ADR-0015 第 6 条)
@Suite("前台放行", .timeLimit(.minutes(1)))
struct ForegroundGateTests {
    @Test("要前台的判定:click 看 move_cursor,其余看 foreground;字符串 true 含大小写与空白")
    func requested() {
        let yes = [("click", "move_cursor", "true"), ("type_text", "foreground", "TRUE"),
                   ("press_key", "foreground", " true\n"), ("scroll", "foreground", "True")]
        for (tool, key, value) in yes {
            #expect(ForegroundRequest.isRequested(ToolCall(name: tool, args: [key: value])), "\(tool) \(value)")
        }
        #expect(ForegroundRequest.isRequested(ToolCall(id: "c", name: "scroll", arguments: .object(["foreground": .bool(true)]))))
        let no = [("click", "foreground", "true"), ("press_key", "move_cursor", "true"), ("press_key", "foreground", "false"),
                  ("press_key", "foreground", "yes"), ("open_app", "foreground", "true")]
        for (tool, key, value) in no {
            #expect(!ForegroundRequest.isRequested(ToolCall(name: tool, args: [key: value])), "\(tool) \(key)=\(value)")
        }
    }

    private let front = ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"])

    @Test("整类一份:规则键是 foreground,问话带应用名,始终允许不分应用")
    func oneKey() {
        let gate = ForegroundProbe(appName: { "备忘录" })
        guard case .confirm(let ruleID, let reason) = gate.verdict(for: front, frontmostBundleID: nil) else {
            Issue.record("应要放行")
            return
        }
        #expect(ruleID == "foreground")
        #expect(reason.contains("备忘录") && reason.contains("键盘鼠标") && !reason.contains("\n"))
        #expect(gate.ask(front)?.always == AlwaysRule(key: "foreground", scope: "任何应用的前台操作"))
        #expect(gate.ask(front)?.kind.key == "foreground")
        #expect(gate.verdict(for: ToolCall(name: "press_key", args: ["key": "enter"]), frontmostBundleID: nil) == .pass)
    }

    @Test("旧的按应用记的键还能给人看,标着已不生效")
    func oldKeys() {
        #expect(AlwaysRuleLabel.describe("foreground:备忘录").target.contains("旧的,已不生效"))
    }

    @Test("认不出应用(取不到名字、或只剩格式字符):直接拒,没有空名规则")
    func unnamedApp() {
        for name in [nil, "", "  ", "\u{200E}"] as [String?] {
            guard case .reject(let reason) = ForegroundProbe(appName: { name }).verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(String(describing: name))")
                continue
            }
            #expect(reason.contains("认不出要操作的是哪个应用"))
        }
    }

    @Test("名字里的格式字符去掉再用(卡上与规则键);带换行、过长的照旧拒")
    func badNames() {
        for name in ["\u{200E}备忘录", "备\u{202E}忘录"] {
            guard case .confirm(let ruleID, let reason) = ForegroundProbe(appName: { name })
                .verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应要放行")
                continue
            }
            #expect(ruleID == "foreground" && reason.contains("「备忘录」"))
        }
        for name in ["a\nb", "a\n", String(repeating: "长", count: 81)] {
            guard case .reject = ForegroundProbe(appName: { name }).verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    private func show(_ name: String, _ show: String = "true") -> ToolCall {
        ToolCall(name: "open_app", args: ["name": name, "show": show])
    }

    private func isConfirm(_ verdict: Verdict, _ expected: String) -> Bool {
        if case .confirm(let ruleID, _) = verdict { ruleID == expected } else { false }
    }

    @Test("动过手之后 show=true:问,按参数里的名字;打开本身不问")
    func showAfterActing() {
        for tool in ["click", "type_text", "press_key", "scroll"] {
            let gate = ForegroundProbe(appName: { "上一个目标" })
            _ = gate.verdict(for: ToolCall(name: tool, args: [:]), frontmostBundleID: nil)
            guard case .confirm(let ruleID, let reason) = gate.verdict(for: show(" 微信 "), frontmostBundleID: nil) else {
                Issue.record("\(tool) 之后应要放行")
                continue
            }
            #expect(ruleID == "foreground")
            #expect(reason.hasPrefix("要用前台操作「微信」吗?"))
            #expect(gate.verdict(for: show("微信", "false"), frontmostBundleID: nil) == .pass)
        }
        let gate = ForegroundProbe(appName: { "备忘录" })
        _ = gate.verdict(for: ToolCall(name: "click", args: [:]), frontmostBundleID: nil)
        for name in ["a\nb", String(repeating: "长", count: 81), "\u{200E}"] {
            guard case .reject = gate.verdict(for: show(name), frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    private final class Front: @unchecked Sendable {
        var pid: pid_t? = 5
        var landing: pid_t? = 5
    }

    private func gate(_ mark: ShownMark, _ front: Front, name: String? = "微信") -> ForegroundProbe {
        ForegroundProbe(appName: { name }, appPID: { front.landing }, shown: mark)
    }

    @Test("带到前面过的应用:各条链共用一份标记,对它动手都要放行")
    func shownMarkShared() {
        let front = Front()
        let mark = ShownMark(recentFront: { front.pid })
        let first = gate(mark, front)
        let second = gate(mark, front)
        #expect(first.verdict(for: show("微信"), frontmostBundleID: nil) == .pass)
        // 门控自己不记:真带到前面了才由 open_app 记
        #expect(first.verdict(for: ToolCall(name: "click", args: [:]), frontmostBundleID: nil) == .pass)
        mark.show(pid: 5, name: "微信")
        for tool in ["click", "type_text", "press_key", "scroll"] {
            for gate in [first, second] {
                guard case .confirm(let ruleID, let reason) = gate.verdict(for: ToolCall(name: tool, args: [:]),
                                                                           frontmostBundleID: nil) else {
                    Issue.record("\(tool) 应要放行")
                    continue
                }
                #expect(ruleID == "foreground" && reason.contains("「微信」"))
            }
        }
        front.landing = 6
        #expect(first.verdict(for: ToolCall(name: "type_text", args: [:]), frontmostBundleID: nil) == .pass)
    }

    @Test("用户自己切走了:标记清掉;应用还没来得及到前面时不算切走")
    func shownMarkDropsWhenUserLeaves() {
        let front = Front()
        front.pid = 9
        let mark = ShownMark(recentFront: { front.pid })
        mark.show(pid: 5, name: "微信")
        let click = ToolCall(name: "click", args: [:])
        #expect(isConfirm(gate(mark, front).verdict(for: click, frontmostBundleID: nil), "foreground"))
        front.pid = 5
        #expect(isConfirm(gate(mark, front).verdict(for: click, frontmostBundleID: nil), "foreground"))
        front.pid = 9
        #expect(gate(mark, front).verdict(for: click, frontmostBundleID: nil) == .pass)
        front.pid = 5
        #expect(gate(mark, front).verdict(for: click, frontmostBundleID: nil) == .pass)
    }

    private func asks(_ mark: ShownMark, _ front: Front, landing: pid_t) -> [Bool] {
        front.landing = landing
        let gate = gate(mark, front)
        return ["type_text", "press_key", "click"].map {
            isConfirm(gate.verdict(for: ToolCall(name: $0, args: [:]), frontmostBundleID: nil), "foreground")
        }
    }

    @Test("带到前面的应用只增不换:再带一个(没到前面,或它退出后换回来),对前一个动手照样要放行")
    func shownMarkAccumulates() {
        let all = [true, true, true], none = [false, false, false]
        for arrived in [false, true] {
            let front = Front()
            let mark = ShownMark(recentFront: { front.pid })
            mark.show(pid: 5, name: "微信")
            mark.show(pid: 6, name: "备忘录")
            if arrived {
                front.pid = 6
                #expect(asks(mark, front, landing: 6) == all)
                front.pid = 5
            }
            #expect(asks(mark, front, landing: 5) == all, "arrived=\(arrived)")
            front.pid = 8 // 组外的应用:用户切走了,整组清掉
            #expect(asks(mark, front, landing: 5) == none)
            #expect(asks(mark, front, landing: 6) == none)
        }
    }

    @Test("认不出的那一笔不被后一次记标记盖掉")
    func unknownSurvivesLaterShow() {
        let front = Front()
        let mark = ShownMark(recentFront: { front.pid })
        mark.showUnknown()
        mark.show(pid: 6, name: "备忘录")
        #expect(asks(mark, front, landing: 5) == [true, true, true])
        front.pid = 6
        #expect(asks(mark, front, landing: 6) == [true, true, true])
        front.pid = 9 // 迟到的那个这才到前面
        #expect(asks(mark, front, landing: 9) == [true, true, true])
        #expect(asks(mark, front, landing: 6) == [true, true, true])
    }

    @Test("带到前面却认不出进程:前台没变时只问落点在前台的;换成别的应用就收编成它,再换走就清")
    func unknownShownApp() {
        let front = Front()
        let mark = ShownMark(recentFront: { front.pid })
        mark.showUnknown()
        func asks(landing: pid_t?, args: [String: String] = [:]) -> [Bool] {
            front.landing = landing
            let gate = gate(mark, front, name: "备忘录")
            return ["click", "type_text", "press_key", "scroll"].map {
                isConfirm(gate.verdict(for: ToolCall(name: $0, args: args), frontmostBundleID: nil), "foreground")
            }
        }
        let all = [true, true, true, true], none = [false, false, false, false]
        #expect(asks(landing: 5) == all)
        #expect(asks(landing: 5, args: ["ref": "e1"]) == all)
        #expect(asks(landing: 8) == none) // 落点在后台:走后台,不抢前台
        #expect(asks(landing: nil) == all)
        front.pid = nil
        #expect(asks(landing: 8) == all)
        front.pid = 9
        #expect(asks(landing: 9) == all)
        #expect(asks(landing: 5) == none)
        #expect(mark.current() == ShownMark.Value(apps: [9: ""]))
        front.pid = 11
        #expect(asks(landing: 9) == none)
        #expect(asks(landing: 11) == none)
        #expect(mark.current() == nil)
    }

    @Test("终端里打带控制字符的文字:与回车同一条规则")
    func terminalControlCharacters() {
        let gate = RuleProbe()
        for text in ["ls\u{0F}", "a\u{0A}", "a\u{0D}", "a\u{0C}", "\u{1B}[A", "a\u{7F}", "a\u{85}", "a\u{9B}", "a\u{2028}b"] {
            let call = ToolCall(name: "type_text", args: ["text": text])
            #expect(isConfirm(gate.verdict(for: call, frontmostBundleID: "com.apple.Terminal"), "terminal-enter"),
                    "\(text.debugDescription)")
            #expect(gate.verdict(for: call, frontmostBundleID: "com.apple.Notes") == .pass)
        }
        let tab = ToolCall(name: "type_text", args: ["text": "a\tb 中文"])
        #expect(gate.verdict(for: tab, frontmostBundleID: "com.apple.Terminal") == .pass)
    }

    @Test("看不见脚本内容、自己会抢前台的写法一律算要前台", arguments: [
        "osascript -e 'tell application \"Safari\" to activate'",
        "osascript -e 'tell application \"Mail\" to reopen'",
        "osascript -e 'tell application \"Finder\" to set frontmost to true'",
        "osascript -l JavaScript -e 'Application(\"Safari\").activate()'",
        "osascript -l JavaScript -e 'Application(\"Finder\").frontmost = true'",
        "osascript -e 'tell app id \"com.apple.systemevents\" to beep'",
        "osascript -e 'run script \"beep\"'",
        "osascript -e 'load script POSIX file \"/tmp/a\"'",
        "osascript -l JavaScript -e 'ObjC.import(\"Cocoa\")'",
        "osascript -l JavaScript -e '$.CGEventPost(0, e)'",
        "osascript -e \"tell application \\\"Notes\\\" to $WHAT\"",
        "osascript -e \"`cat /tmp/a`\"",
        "osascript <<EOF\ntell application \"Notes\" to $WHAT\nEOF",
        "osascript <<EOF\n`cat /tmp/a`\nEOF",
        "osascript <<< \"$SCRIPT\"",
        "osascript /tmp/payload -e 'beep'",
        "osascript -l JavaScript ~/x -e 1",
        // 安全审查列的漏判命令(原样)
        "osascript -e \"`cat f`\"",
        "osascript <<< \"$S\"",
        "osascript <<EOF\n$(cat f)\nEOF",
        "osascript -e 'run script (read POSIX file \"/tmp/x\")'",
        "osascript /tmp/foo -e x",
        "osascript -l JavaScript -e 'ObjC.import(\"CoreGraphics\"); $.CGEventPost(0, e)'",
        "osascript -e 'tell application \"X\" to activate'",
        "osascript -e 'tell application id \"com.apple.systemevents\" to set frontmost of process \"X\" to true'",
    ])
    func unseenScripts(command: String) {
        #expect(ScriptCommand.usesForeground(command))
    }

    @Test("脚本要不要前台:界面脚本与看不见内容的要,只问数据的内联脚本不要,拿不准算要")
    func scriptNeedsForeground() {
        let yes = [
            "osascript -e 'tell application \"System Events\" to keystroke \"a\"'",
            "osascript -l JavaScript -e 'Application(\"System Events\").keyCode(36)'",
            "osascript -e 'tell app \"Safari\" to click button 1'",
            "osascript fix.scpt", "osascript", "cat x | osascript", "osascript < a.txt", "./fix.applescript",
            "automator ~/a.workflow", "osascript -l JavaScript x.js", "osascript -e \"$SCRIPT\"",
            "osascript -e 'beep' && osascript other",
        ]
        let no = [
            "git status", "shortcuts run 整理桌面",
            "osascript -e 'tell application \"Notes\" to get name of notes'",
            "osascript <<'EOF'\ntell application \"Music\" to get name of current track\nEOF",
            "/usr/bin/osascript -e 'beep' 2>&1",
        ]
        for command in yes {
            #expect(ScriptCommand.needsForeground(command), "应要前台:\(command)")
            #expect(ScriptCommand.usesForeground(command), "应要前台:\(command)")
        }
        for command in no { #expect(!ScriptCommand.needsForeground(command), "不该要前台:\(command)") }
    }

    @Test("run_script 放行卡:要前台的多一句,规则 id 不变")
    func scriptReason() {
        let command = "osascript -e 'tell application \"System Events\" to keystroke \"a\"'"
        let gate = RuleProbe()
        guard case .confirm(let ruleID, let reason) = gate.verdict(for: ToolCall(name: "run_script", args: ["command": command]),
                                                                   frontmostBundleID: nil) else {
            Issue.record("应要放行")
            return
        }
        #expect(ruleID == "run-script:\(command)")
        #expect(reason.hasPrefix("执行命令?(会操作界面,必要时先把目标应用切到前台)\n"))
    }
}

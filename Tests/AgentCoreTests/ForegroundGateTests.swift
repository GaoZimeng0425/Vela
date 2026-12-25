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

    @Test("规则 id 按应用名,可始终允许;取不到名字不给始终允许")
    func ruleIDs() {
        let gate = ForegroundGateKeeper(appName: { "备忘录" })
        guard case .confirm(let ruleID, let reason) = gate.verdict(for: front, frontmostBundleID: nil) else {
            Issue.record("应要放行")
            return
        }
        #expect(ruleID == "foreground:备忘录")
        #expect(reason.contains("备忘录") && reason.contains("键盘鼠标") && !reason.contains("\n"))
        #expect(gate.alwaysRule(for: ruleID)?.key == ruleID)
        #expect(gate.alwaysMatch(ruleID: ruleID, allowed: [ruleID]) == ruleID)
        #expect(RuleTableGateKeeper.describe(ruleID) == AlwaysRuleLabel(kind: "前台操作", target: "备忘录"))

        #expect(gate.verdict(for: ToolCall(name: "press_key", args: ["key": "enter"]), frontmostBundleID: nil) == .pass)
    }

    @Test("认不出应用(取不到名字、或只剩格式字符):直接拒,没有空名规则")
    func unnamedApp() {
        for name in [nil, "", "  ", "\u{200E}"] as [String?] {
            guard case .reject(let reason) = ForegroundGateKeeper(appName: { name }).verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(String(describing: name))")
                continue
            }
            #expect(reason.contains("认不出要操作的是哪个应用"))
        }
    }

    @Test("名字里的格式字符去掉再用(卡上与规则键);带换行、过长的照旧拒")
    func badNames() {
        for name in ["\u{200E}备忘录", "备\u{202E}忘录"] {
            guard case .confirm(let ruleID, let reason) = ForegroundGateKeeper(appName: { name })
                .verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应要放行")
                continue
            }
            #expect(ruleID == "foreground:备忘录" && reason.contains("「备忘录」"))
        }
        for name in ["a\nb", "a\n", String(repeating: "长", count: 81)] {
            guard case .reject = ForegroundGateKeeper(appName: { name }).verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    private func show(_ name: String, _ show: String = "true") -> ToolCall {
        ToolCall(name: "open_app", args: ["name": name, "show": show])
    }

    private final class Landing: @unchecked Sendable {
        var name: String? = "备忘录"
    }

    private func isConfirm(_ verdict: Verdict, _ expected: String) -> Bool {
        if case .confirm(let ruleID, _) = verdict { ruleID == expected } else { false }
    }

    @Test("动过手之后 show=true:问,按参数里的名字;打开本身不问")
    func showAfterActing() {
        for tool in ["click", "type_text", "press_key", "scroll"] {
            let gate = ForegroundGateKeeper(appName: { "上一个目标" })
            _ = gate.verdict(for: ToolCall(name: tool, args: [:]), frontmostBundleID: nil)
            guard case .confirm(let ruleID, let reason) = gate.verdict(for: show(" 微信 "), frontmostBundleID: nil) else {
                Issue.record("\(tool) 之后应要放行")
                continue
            }
            #expect(ruleID == "foreground:微信")
            #expect(reason.hasPrefix("把「微信」带到前面?"))
            #expect(gate.verdict(for: show("微信", "false"), frontmostBundleID: nil) == .pass)
        }
        let gate = ForegroundGateKeeper(appName: { "备忘录" })
        _ = gate.verdict(for: ToolCall(name: "click", args: [:]), frontmostBundleID: nil)
        for name in ["a\nb", String(repeating: "长", count: 81), "\u{200E}"] {
            guard case .reject = gate.verdict(for: show(name), frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    @Test("动手之前 show=true 不问;之后对那个应用的动作都要放行;换到别的应用不问,换回来还问")
    func shownThenActing() {
        for tool in ["click", "type_text", "press_key", "scroll"] {
            let landing = Landing()
            let gate = ForegroundGateKeeper(appName: { landing.name })
            #expect(gate.verdict(for: show("WeChat"), frontmostBundleID: nil) == .pass)
            landing.name = "微信"
            let call = ToolCall(name: tool, args: [:])
            guard case .confirm(let ruleID, let reason) = gate.verdict(for: call, frontmostBundleID: nil) else {
                Issue.record("\(tool) 应要放行")
                continue
            }
            #expect(ruleID == "foreground:微信" && reason.hasPrefix("在前台操作「微信」?"))
            // 同一个应用换个叫法再后台打开一次,标记不掉
            #expect(gate.verdict(for: show("微信", "false"), frontmostBundleID: nil) == .pass)
            #expect(isConfirm(gate.verdict(for: call, frontmostBundleID: nil), "foreground:微信"))
            landing.name = "Safari"
            #expect(gate.verdict(for: call, frontmostBundleID: nil) == .pass)
            landing.name = "微信"
            #expect(isConfirm(gate.verdict(for: call, frontmostBundleID: nil), "foreground:微信"))
        }
        // 显示之后紧接着换目标:换之前那次 open_app 的落点就是刚显示的应用
        let landing = Landing()
        let gate = ForegroundGateKeeper(appName: { landing.name })
        _ = gate.verdict(for: show("微信"), frontmostBundleID: nil)
        landing.name = "微信"
        _ = gate.verdict(for: show("Safari", "false"), frontmostBundleID: nil)
        landing.name = "Safari"
        #expect(gate.verdict(for: ToolCall(name: "type_text", args: [:]), frontmostBundleID: nil) == .pass)
        // 每条链各记各的
        #expect(ForegroundGateKeeper(appName: { "微信" }).verdict(for: ToolCall(name: "click", args: [:]),
                                                                frontmostBundleID: nil) == .pass)
    }

    @Test("终端里打带控制字符的文字:与回车同一条规则")
    func terminalControlCharacters() {
        let gate = RuleTableGateKeeper()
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
    ])
    func unseenScripts(command: String) {
        #expect(ScriptCommand.needsForeground(command))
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
        for command in yes { #expect(ScriptCommand.needsForeground(command), "应要前台:\(command)") }
        for command in no { #expect(!ScriptCommand.needsForeground(command), "不该要前台:\(command)") }
    }

    @Test("run_script 放行卡:要前台的多一句,规则 id 不变")
    func scriptReason() {
        let command = "osascript -e 'tell application \"System Events\" to keystroke \"a\"'"
        let gate = RuleTableGateKeeper()
        guard case .confirm(let ruleID, let reason) = gate.verdict(for: ToolCall(name: "run_script", args: ["command": command]),
                                                                   frontmostBundleID: nil) else {
            Issue.record("应要放行")
            return
        }
        #expect(ruleID == "run-script:\(command)")
        #expect(reason.hasPrefix("执行命令?(会操作界面,必要时先把目标应用切到前台)\n"))
    }
}

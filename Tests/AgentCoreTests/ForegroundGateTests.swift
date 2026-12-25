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

        let unknown = ForegroundGateKeeper(appName: { nil })
        guard case .confirm(let bare, let text) = unknown.verdict(for: front, frontmostBundleID: nil) else {
            Issue.record("应要放行")
            return
        }
        #expect(bare == "foreground:")
        #expect(text.contains("要操作的应用"))
        #expect(unknown.alwaysRule(for: bare) == nil)
        #expect(gate.verdict(for: ToolCall(name: "press_key", args: ["key": "enter"]), frontmostBundleID: nil) == .pass)
    }

    @Test("应用名带换行、不可见字符或过长:直接拒")
    func badNames() {
        for name in ["a\nb", "a\u{202E}b", String(repeating: "长", count: 81)] {
            guard case .reject = ForegroundGateKeeper(appName: { name }).verdict(for: front, frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    private func show(_ name: String) -> ToolCall { ToolCall(name: "open_app", args: ["name": name, "show": "true"]) }

    @Test("open_app show=true:还没动过手不问;动过手之后问,按参数里的名字;每条链各记各的")
    func showAfterActing() {
        for tool in ["click", "type_text", "press_key", "scroll"] {
            let gate = ForegroundGateKeeper(appName: { "上一个目标" })
            #expect(gate.verdict(for: show("微信"), frontmostBundleID: nil) == .pass)
            _ = gate.verdict(for: ToolCall(name: tool, args: [:]), frontmostBundleID: nil)
            guard case .confirm(let ruleID, let reason) = gate.verdict(for: show(" 微信 "), frontmostBundleID: nil) else {
                Issue.record("\(tool) 之后应要放行")
                continue
            }
            #expect(ruleID == "foreground:微信")
            #expect(reason.hasPrefix("把「微信」带到前面?"))
            #expect(gate.verdict(for: ToolCall(name: "open_app", args: ["name": "微信"]), frontmostBundleID: nil) == .pass)
            #expect(ForegroundGateKeeper(appName: { nil }).verdict(for: show("微信"), frontmostBundleID: nil) == .pass)
        }
        let gate = ForegroundGateKeeper(appName: { nil })
        _ = gate.verdict(for: ToolCall(name: "click", args: [:]), frontmostBundleID: nil)
        for name in ["a\nb", "a\u{202E}b", String(repeating: "长", count: 81)] {
            guard case .reject = gate.verdict(for: show(name), frontmostBundleID: nil) else {
                Issue.record("应直接拒:\(name)")
                continue
            }
        }
    }

    @Test("自己会抢前台的脚本(activate / reopen / set frontmost)也要前台")
    func selfActivatingScripts() {
        for command in [
            "osascript -e 'tell application \"Safari\" to activate'",
            "osascript -e 'tell application \"Mail\" to reopen'",
            "osascript -e 'tell application \"Finder\" to set frontmost to true'",
            "osascript -l JavaScript -e 'Application(\"Safari\").activate()'",
        ] { #expect(ScriptCommand.needsForeground(command), "应要前台:\(command)") }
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

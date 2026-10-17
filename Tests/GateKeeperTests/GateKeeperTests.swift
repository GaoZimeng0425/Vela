import Testing
@testable import GateKeeper

@Suite("GateKeeper")
struct GateKeeperTests {
    let keeper = RuleTableGateKeeper()

    @Test("规则 1:终端类 app 上的回车要 confirm")
    func terminalEnter() {
        let v = keeper.verdict(for: ("press_key", ["key": "enter"]), frontmostBundleID: "com.apple.Terminal")
        #expect(v == .confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?"))

        let v2 = keeper.verdict(for: ("press_key", ["key": "Return"]), frontmostBundleID: "dev.zap.Zap")
        #expect(v2 == .confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?"))
    }

    @Test("规则 1 不触发:非终端 app / 非回车 / 无前台信息")
    func terminalEnterNotTriggered() {
        #expect(keeper.verdict(for: ("press_key", ["key": "enter"]), frontmostBundleID: "com.apple.Safari") == .pass)
        #expect(keeper.verdict(for: ("press_key", ["key": "enter"]), frontmostBundleID: nil) == .pass)
        #expect(keeper.verdict(for: ("press_key", ["key": "cmd+c"]), frontmostBundleID: "com.apple.Terminal") == .pass)
    }

    @Test("规则 2:任意 ⌘Q 要 confirm(不挑 app)")
    func cmdQAnywhere() {
        #expect(keeper.verdict(for: ("press_key", ["key": "cmd+q"]), frontmostBundleID: "com.apple.Safari")
            == .confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?"))
        #expect(keeper.verdict(for: ("press_key", ["key": "cmd + Q"]), frontmostBundleID: nil)
            == .confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?"))
    }

    @Test("规则 3:run_shortcut 要 confirm(可含 Shell 动作)")
    func runShortcutGated() {
        let v = keeper.verdict(for: ("run_shortcut", ["name": "倒计时"]), frontmostBundleID: nil)
        guard case .confirm(let ruleID, let reason) = v else {
            Issue.record("run_shortcut 应触发 confirm")
            return
        }
        #expect(ruleID == "run-shortcut")
        #expect(reason.contains("倒计时"))
    }

    @Test("delete_selection 与其他工具默认直通")
    func defaultPass() {
        #expect(keeper.verdict(for: ("delete_selection", [:]), frontmostBundleID: "com.apple.Terminal") == .pass)
        #expect(keeper.verdict(for: ("open_app", ["name": "微信"]), frontmostBundleID: nil) == .pass)
        #expect(keeper.verdict(for: ("type_text", ["text": "rm -rf"]), frontmostBundleID: "com.apple.Terminal") == .pass)
        #expect(keeper.verdict(for: ("open_app", ["name": "微信"]), frontmostBundleID: nil) == .pass)
    }

    @Test("会话放行记忆:同类一次,reset 清空")
    @MainActor
    func sessionGateMemory() {
        let gate = SessionGate()
        let v = Verdict.confirm(ruleID: "cmd-q", reason: "x")
        #expect(!gate.isGranted(v))       // 初始未放行
        gate.grant(v)
        #expect(gate.isGranted(v))        // 放行后同类自动过
        gate.reset()
        #expect(!gate.isGranted(v))       // 会话结束重置
        #expect(gate.isGranted(.pass))    // pass 恒放行
    }
}

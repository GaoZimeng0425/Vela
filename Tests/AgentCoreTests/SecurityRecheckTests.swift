import Testing
@testable import AgentCore

/// 安全复查最后一轮(ADR-0025 第 9 节)
@Suite("审批:安全复查末轮", .timeLimit(.minutes(1)))
struct SecurityRecheckTests {
    @Test("写进文件再跑、heredoc 喂解释器、引号切不齐的,照样问前台", arguments: [
        "cat > /tmp/x.sh <<'EOF'\nosascript -e 'tell app \"System Events\" to keystroke \"a\"'\nEOF\nsh /tmp/x.sh",
        #"echo "osascript fix.scpt" > /tmp/x.sh; sh /tmp/x.sh"#,
        #"echo "osascript fix.scpt" | tee /tmp/x.sh; /tmp/x.sh"#,
        "python3 <<'EOF'\nimport subprocess\nsubprocess.run([\"osascript\", \"a.scpt\"])\nEOF",
        "ruby <<'EOF'\nsystem('osascript a.scpt')\nEOF",
        #"echo $'a\'b'; osascript a.scpt"#,
    ])
    func indirectScripts(_ command: String) {
        #expect(ScriptCommand.usesForeground(command))
    }

    @Test("带重定向的只读命令不误报", arguments: [
        "rg osascript Sources 2>/dev/null | head", "cat <<EOF > n.txt\nosascript x.scpt\nEOF",
        "git commit -m \"don't call osascript\" > log.txt", "/usr/bin/grep osascript a > b",
    ])
    func redirectedReaders(_ command: String) {
        #expect(!ScriptCommand.usesForeground(command))
    }

    @Test("只读名单里会替人跑程序的参数", arguments: [
        "git -c core.pager='osascript a.scpt' log", "git rebase -x 'osascript a.scpt' main",
        "git rebase --exec='osascript a.scpt' main", "git submodule foreach 'osascript a.scpt'",
        "git bisect run osascript a.scpt", "find . -execdir osascript a.scpt ;", "find . -ok osascript a.scpt ;",
        "rg --pre osascript x a.scpt", "man -P 'osascript a.scpt' ls",
    ])
    func readersRunningPrograms(_ command: String) {
        #expect(ScriptCommand.usesForeground(command))
    }

    @Test("放开 open 的那一行还跑别的代码、或打开什么看不见:归看不清", arguments: [
        "open -g ./没有.txt; sh ./x.sh", "false && open -g a.txt; sh ./x.sh", #"X=P.app; open -g "$X""#,
        "open -g P.ap?", "open -g *.app", "open -g $(cat n)", "open -g \u{60}cat n\u{60}", "echo P.app | xargs open -g",
        "gh pr view --web; sh x.sh", "code .; sh x.sh", "open -g a.txt; ./x", "open -g a.txt; python3 x.py",
        "open -g a.txt && make", "open -g a.txt; npm run build", "open -g a.txt; source x.sh",
        "open -g a.txt; python3 < x.py", "osascript -e 'beep'; sh x.sh",
    ])
    func openBesideCode(_ command: String) {
        #expect(RiskyCommand.risks(in: command).contains(.opaque))
    }

    @Test("单纯的 open 不算看不清", arguments: [
        "open out.png", "cd d && open .", "git push && gh pr view --web", #"open "https://a.b/s?q=1&n=[2]""#,
        "code .", "open a.txt 2>/dev/null", "python3 -m webbrowser https://a.b", "sh x.sh", "make && ./run",
    ])
    func plainOpen(_ command: String) {
        #expect(!RiskyCommand.risks(in: command).contains(.opaque))
    }

    @Test("run_script:同时点到 .vela 和 remote-token 才拒;往终端打字只看 remote-token")
    func tokenRejection() {
        #expect(RiskyCommand.rejection(of: "cd ~/.vela && cat remote-token") != nil)
        for command in ["rg remote-token Sources", #"git commit -m "修 remote-token 封读""#] {
            #expect(RiskyCommand.rejection(of: command) == nil, "\(command)")
        }
        #expect(RiskyCommand.rejection(of: "cat remote-token", typedIntoTerminal: true) != nil)
    }

    @Test("只弹通知、对话框的脚本提到 Vela 不拒", arguments: [
        #"osascript -e 'display notification "Vela 构建完成"'"#, #"osascript -e 'display dialog "放行"'"#,
    ])
    func notices(_ command: String) {
        #expect(RiskyCommand.rejection(of: command) == nil)
    }

    @Test("夹带别的动作的照拒", arguments: [
        #"osascript -e 'tell application "Vela" to display dialog "x"'"#,
        #"osascript -e 'display notification "x"' -e 'tell application "Vela" to quit'"#,
        #"osascript -e 'display dialog (do shell script "open -a Vela") & "Vela"'"#,
        #"osascript -e 'display notification "x"'; osascript -e 'click button "放行" of window 1'"#,
    ])
    func disguisedNotices(_ command: String) {
        #expect(RiskyCommand.rejection(of: command) != nil)
    }

    @Test("放开 open 的那一行接着的不是无害命令,一律看不清", arguments: [
        #"open -g a.txt; python3 -c "import subprocess; subprocess.run(['open','-g','P.app'])""#,
        "open -g a.txt; python3 -m x", "open -g a.txt; find . -name x.sh -exec sh {} \\;",
        #"open -g a.txt; awk 'BEGIN{system("sh x.sh")}'"#, "open -g a.txt; git -c alias.z='!sh x.sh' z",
        "open -g a.txt; ./test", "python3 -m http.server & open http://localhost:8000",
    ])
    func openBesideAnything(_ command: String) {
        #expect(RiskyCommand.risks(in: command).contains(.opaque))
    }

    @Test("无害的陪同命令不算", arguments: [
        "mkdir -p a && open a", "open a.txt >/dev/null 2>&1", "open a.txt &>log; sleep 1", "D=a; cd $D && open .",
        "if [ -f a ]; then open a; fi", "curl -so a.png https://a.b/c && open a.png", "(cd d && pwd && open .)",
    ])
    func harmlessNeighbors(_ command: String) {
        #expect(!RiskyCommand.risks(in: command).contains(.opaque))
    }

    @Test("通知后面换行接着写、参数里带展开的照拒", arguments: [
        "osascript -e 'display notification \"x\"\nquit application \"Vela\"'",
        "osascript -e 'display notification \"x\" using terms from application \"System Events\"\n"
            + "click button \"放行\" of window 1 of process \"Vela\" of application \"System Events\"\nend using terms from'",
        #"osascript -e 'display dialog "x\" & "Vela"'"#, #"osascript -e "display notification \"$(cat f)\"" -e 'display dialog "Vela"'"#,
        #"osascript -e 'display dialog (system info) & "Vela"'"#,
    ])
    func smuggledNotices(_ command: String) {
        #expect(RiskyCommand.rejection(of: command) != nil)
    }

    @Test("带参数的通知、对话框照放", arguments: [
        #"osascript -e 'display notification "Vela 构建完成" with title "Vela" subtitle "ok" sound name "Glass"'"#,
        #"osascript -e 'display dialog "Vela" buttons {"好", "取消"} default button "好" with icon note giving up after 5'"#,
    ])
    func decoratedNotices(_ command: String) {
        #expect(RiskyCommand.rejection(of: command) == nil)
    }

    @Test("gh 的写操作归改写远端", arguments: [
        "gh repo edit --visibility public", "gh repo archive o/r", "gh repo rename n", "gh secret set K",
        "gh secret delete K", "gh variable set K", "gh pr close 1", "gh issue close 2", "gh release create v1",
        "gh release delete v1", "gh release edit v1", "gh -R o/r workflow run ci.yml",
    ])
    func ghWrites(_ command: String) {
        #expect(RiskyCommand.risks(in: command).contains(.remote))
    }

    @Test("解释器里起子进程跑 rm 归删除", arguments: [
        #"python3 -c 'import subprocess; subprocess.run(["rm", "-rf", "x"])'"#,
        #"python3 -c 'import os; os.system("rm x")'"#,
        #"python3 -c 'import subprocess; subprocess.check_call("cd d && rm x", shell=True)'"#,
        #"ruby -e 'system("rm", "x")'"#,
    ])
    func interpreterRemoves(_ command: String) {
        #expect(RiskyCommand.risks(in: command).contains(.delete))
    }
}

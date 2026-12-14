import Foundation
import Testing
@testable import AgentCore

/// 命令头(ADR-0025 第 3 节):哪些命令有命令头、记成什么;拼接与动态写法的一律没有。
@Suite("ScriptHead")
struct ScriptHeadTests {
    private func key(_ command: String) -> String? { ScriptHead.rule(command)?.key }
    private func scope(_ command: String) -> String? { ScriptHead.rule(command)?.scope }

    @Test("多词命令:程序名 + 子命令;子命令之后的参数与选项不进命令头", arguments: [
        ("git status -s", "run-script:git status"),
        ("git status --porcelain", "run-script:git status"),
        ("git commit -m \"修好了\"", "run-script:git commit"),
        ("brew list --cask", "run-script:brew list"),
        ("docker ps -a", "run-script:docker ps"),
        ("npm run build -- --watch", "run-script:npm run build"),
        ("swift package build", "run-script:swift package build"),
        ("swift build", "run-script:swift build"),
        ("go build ./...", "run-script:go build"),
    ])
    func familyHead(_ command: String, _ expected: String) {
        #expect(key(command) == expected)
    }

    @Test("其余程序:整条命令就是命令头——「允许一次 rm」不能变成「任何 rm 都不问」", arguments: [
        "rm -rf build", "ls -la", "cat notes.txt", "mkdir -p a/b", "xcodebuild -scheme Vela build",
        "cat 文稿/备忘.txt", "ssh git@github.com", "curl -s https://example.com/a", "find . -name x -delete",
    ])
    func wholeCommand(_ command: String) {
        #expect(key(command) == "run-script:" + command)
    }

    @Test("词间的多余空白不进命令头:与压成一个空格的写法是同一条", arguments: [
        ("git   status", "run-script:git status"),
        ("ls\t-la", "run-script:ls -la"),
        ("git\tcommit\t-m \"a b\"", "run-script:git commit"),
    ])
    func whitespaceNormalized(_ command: String, _ expected: String) {
        #expect(key(command) == expected)
    }

    @Test("拼接与动态写法:没有命令头,不套用清单也不给「始终允许」", arguments: [
        "git status; rm -rf ~", "git status && rm -rf ~", "git status || rm x", "git status | sh",
        "git status > ~/.zshrc", "git status >> out", "git status < in", "git status 2>&1",
        "git status $(rm -rf ~)", "git status `rm`", "echo $HOME", "echo ${HOME}", "echo *", "ls ?.txt",
        "ls [ab]*", "echo {a,b}", "cd ~/x", "git status # 注释", "git status &", "! git status",
        "git status\nrm -rf ~", "FOO=1 git status", "=git status", "git status \\; ls",
        "git status --open-files-in-pager=rm", "git clone --upload-pack=evil x", "git diff --output=/tmp/x",
        "git diff --ext-diff", "git push --exec=evil", "git status -fprint x",
        "git status \"$(rm)\"", "git status \"$HOME\"", "git status 'a", "git status %h", "git status --format=%h",
        "git \"status\"", "'git' status", "ls x\u{00A0}y", "echo a\u{2028}b",
    ])
    func noHeadForCompound(_ command: String) {
        #expect(key(command) == nil, "\(command.debugDescription)")
    }

    @Test("程序名带路径、选项排在子命令前面:没有命令头", arguments: [
        "/bin/bash x.sh", "./script.sh", "/usr/bin/git status", "../bin/tool",
        "git -C dir status", "git --no-pager status", "npm --silent run build", "swift package", "npm run",
    ])
    func noHeadForPathOrLeadingOption(_ command: String) {
        #expect(key(command) == nil, "\(command.debugDescription)")
    }

    @Test("shell、解释器、再起别的程序的包装、脚本宿主:不给「始终允许」", arguments: [
        "bash x.sh", "sh -c ls", "zsh -l -c ls", "python x.py", "python3 -m http.server", "python3.12 x.py", "PYTHON=x.py",
        "node x.js", "perl -e 1", "ruby x.rb", "osascript -e 'beep'", "shortcuts run 倒计时", "automator x.workflow",
        "env FOO=1 ls", "xargs rm", "eval ls", "exec ls", "nohup ls", "time ls", "nice ls", "Sudo git status",
        "open -a Safari", "npx create-react-app", "awk '1'", "launchctl list",
    ])
    func noAlwaysForRunners(_ command: String) {
        #expect(key(command) == nil, "\(command.debugDescription)")
    }

    @Test("跑脚本的子命令带上那一个词:别的脚本不算;带路径的脚本没有命令头", arguments: [
        ("npm run test", "run-script:npm run test"),
        ("pnpm dlx cowsay hi", "run-script:pnpm dlx cowsay"),
        ("swift package test --filter X", "run-script:swift package test"),
    ])
    func runnerTakesTarget(_ command: String, _ expected: String) {
        #expect(key(command) == expected)
        #expect(key("npm run ./build.js") == nil)
        #expect(key("swift run ./cmd/x") == nil)
    }

    @Test("清单匹配:对得上命令头的才算;拼接的、换了子命令的、别的参数的整条命令都不算")
    func matching() {
        let gate = RuleTableGateKeeper()
        let allowed: Set<String> = ["run-script:git status", "run-script:rm -rf build", "run-shortcut:倒计时", "cmd-q"]
        // 同命令头、参数不同:对得上
        #expect(gate.alwaysMatch(ruleID: "run-script:git status -s", allowed: allowed) == "run-script:git status")
        #expect(gate.alwaysMatch(ruleID: "run-script:git   status", allowed: allowed) == "run-script:git status")
        // 整条命令记的:只认这一条(空白压平后相同)
        #expect(gate.alwaysMatch(ruleID: "run-script:rm -rf build", allowed: allowed) == "run-script:rm -rf build")
        #expect(gate.alwaysMatch(ruleID: "run-script:rm  -rf  build", allowed: allowed) == "run-script:rm -rf build")
        #expect(gate.alwaysMatch(ruleID: "run-script:rm -rf ~", allowed: allowed) == nil)
        // 换了子命令、拼接、重定向、选项在前:不算
        #expect(gate.alwaysMatch(ruleID: "run-script:git push", allowed: allowed) == nil)
        #expect(gate.alwaysMatch(ruleID: "run-script:git status; rm -rf ~", allowed: allowed) == nil)
        #expect(gate.alwaysMatch(ruleID: "run-script:git status > ~/.zshrc", allowed: allowed) == nil)
        #expect(gate.alwaysMatch(ruleID: "run-script:git -c core.pager=x status", allowed: allowed) == nil)
        // 其余规则按规则 id 原样比
        #expect(gate.alwaysMatch(ruleID: "run-shortcut:倒计时", allowed: allowed) == "run-shortcut:倒计时")
        #expect(gate.alwaysMatch(ruleID: "run-shortcut:发邮件", allowed: allowed) == nil)
        #expect(gate.alwaysMatch(ruleID: "cmd-q", allowed: allowed) == "cmd-q")
        #expect(gate.alwaysMatch(ruleID: "terminal-enter", allowed: allowed) == nil)
        // 清单里被塞了不认识的键、残缺的键:对不上任何规则
        let junk: Set<String> = ["terminal-enter ", "run-script:git", "run-shortcut:", "run-script:bash x.sh"]
        #expect(gate.alwaysMatch(ruleID: "terminal-enter", allowed: junk) == nil)
        #expect(gate.alwaysMatch(ruleID: "run-script:git status", allowed: junk) == nil)
        #expect(gate.alwaysMatch(ruleID: "run-script:bash x.sh", allowed: junk) == nil)
    }

    @Test("范围说明:审批卡上点之前看得到管多大")
    func scopes() {
        #expect(scope("git status -s") == "命令头「git status」")
        #expect(scope("rm -rf build") == "这一条命令「rm -rf build」")
        let gate = RuleTableGateKeeper()
        #expect(gate.alwaysRule(for: "run-shortcut:倒计时") == AlwaysRule(key: "run-shortcut:倒计时", scope: "快捷指令「倒计时」"))
        #expect(gate.alwaysRule(for: "quit-app:wechat")?.scope == "退出应用「wechat」")
        #expect(gate.alwaysRule(for: "terminal-enter")?.scope == "在终端里按回车")
        #expect(gate.alwaysRule(for: "cmd-q")?.scope == "⌘Q 退出应用")
        #expect(gate.alwaysRule(for: "run-script:bash x.sh") == nil)
        #expect(gate.alwaysRule(for: "run-shortcut:") == nil)
        #expect(gate.alwaysRule(for: "没听过的规则") == nil)
        // 太长的命令只给开头
        let long = "cat " + String(repeating: "很长的路径/", count: 20)
        #expect(gate.alwaysRule(for: "run-script:\(long)")?.scope.hasSuffix("…」") == true)
    }

    @Test("清单里的键怎么给人看")
    func labels() {
        #expect(RuleTableGateKeeper.describe("run-script:git status") == AlwaysRuleLabel(kind: "脚本", target: "git status"))
        #expect(RuleTableGateKeeper.describe("quit-app:wechat") == AlwaysRuleLabel(kind: "退出应用", target: "wechat"))
        #expect(RuleTableGateKeeper.describe("run-shortcut:倒计时") == AlwaysRuleLabel(kind: "快捷指令", target: "倒计时"))
        #expect(RuleTableGateKeeper.describe("terminal-enter") == AlwaysRuleLabel(kind: "按键", target: "在终端里按回车"))
        #expect(RuleTableGateKeeper.describe("别的") == AlwaysRuleLabel(kind: "其他", target: "别的"))
    }

    @Test("执行器拿的是协议类型:经 `any GateKeeping` 调过去,到的也是规则表自己的实现(不是「按规则原样记」的默认实现)")
    func dispatchesThroughProtocol() {
        let gate: any GateKeeping = RuleTableGateKeeper()
        #expect(gate.alwaysRule(for: "run-script:bash x.sh") == nil)
        #expect(gate.alwaysRule(for: "run-script:git status; rm -rf ~") == nil)
        #expect(gate.alwaysRule(for: "run-script:git status -s")?.key == "run-script:git status")
        #expect(gate.alwaysMatch(ruleID: "run-script:git status -s", allowed: ["run-script:git status"]) == "run-script:git status")
        #expect(gate.alwaysMatch(ruleID: "run-script:git status; rm -rf ~", allowed: ["run-script:git status"]) == nil)
        // 别的实现(测试替身那种)才有默认:按规则 id 原样记、原样比
        struct Plain: GateKeeping {
            func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .pass }
        }
        let plain: any GateKeeping = Plain()
        #expect(plain.alwaysRule(for: "r")?.key == "r")
        #expect(plain.alwaysMatch(ruleID: "r", allowed: ["r"]) == "r")
    }
}

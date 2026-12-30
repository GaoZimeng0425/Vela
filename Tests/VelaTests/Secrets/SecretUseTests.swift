import AgentCore
import CommonTools
import Foundation
import ProcessRunner
import SecretVault
import Testing
@testable import Vela

/// 引用在动手的那一刻换回真值(ADR-0040)
@Suite("执行时填回密钥", .timeLimit(.minutes(5)))
struct SecretUseTests {
    private static let secret = "Tr0ub4 dor&3$x'y"

    private final class Hands: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [ToolCall] = []
        let reply: String
        init(reply: String = "好了") { self.reply = reply }
        var received: [ToolCall] { lock.withLock { calls } }
        let specs = [ToolSpec(name: "type_text", description: "打字", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { calls.append(call) }
            return .success(reply)
        }
    }

    /// 存一条密钥进去,给出对换处与它的引用
    private func masker() async throws -> (SecretMasker, SecretRef) {
        let vault = InMemoryVault()
        return (SecretMasker(vault: vault), try await vault.store(Self.secret, label: "测试"))
    }

    @Test("参数里的引用填成真值再交给工具;工具回报里的真值换回引用")
    func fillsArguments() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        #expect(await masker.mask("password=Tr0ub4dor-3x") == "password=⟦secret:1⟧")
        let hands = Hands(reply: "已输入:Tr0ub4dor-3x")
        let result = try await SecretResolvingTools(inner: hands, masker: masker)
            .execute(ToolCall(id: "c", name: "type_text", arguments: .object(["text": .string("⟦secret:1⟧"), "tags": .array([.string("a⟦secret:1⟧")])])))
        #expect(hands.received.map(\.arguments) == [.object(["text": .string("Tr0ub4dor-3x"), "tags": .array([.string("aTr0ub4dor-3x")])])])
        #expect(result.detail == "已输入:⟦secret:1⟧")
    }

    @Test("引用写在参数的键名里也填")
    func fillsKeys() async throws {
        let (masker, ref) = try await masker()
        let hands = Hands()
        _ = try await SecretResolvingTools(inner: hands, masker: masker)
            .execute(ToolCall(id: "c", name: "type_text", arguments: .object(["headers": .object([ref.text: .string("x")])])))
        #expect(hands.received.first?.arguments == .object(["headers": .object([Self.secret: .string("x")])]))
    }

    @Test("密钥不在了:不动手,说清楚是哪个")
    func missing() async throws {
        let hands = Hands()
        let result = try await SecretResolvingTools(inner: hands, masker: SecretMasker(vault: InMemoryVault()))
            .execute(ToolCall(name: "type_text", args: ["text": "⟦secret:9⟧"]))
        #expect(hands.received.isEmpty)
        #expect(!result.ok)
        #expect(result.effect == .rejected)
        #expect(result.detail.contains("⟦secret:9⟧"))
    }

    @Test("跑命令的不在参数里填:真值不能进命令行")
    func scriptKeepsReference() async throws {
        let (masker, ref) = try await masker()
        let hands = Hands()
        _ = try await SecretResolvingTools(inner: hands, masker: masker).execute(ToolCall(name: "run_script", args: ["command": "echo \(ref.text)"]))
        #expect(hands.received.first?.string("command") == "echo \(ref.text)")
    }

    // MARK: - 命令

    /// 写法 → shell 应该打印出什么(`<S>` 处是密钥)
    private static let commands: [(written: String, prints: String)] = [
        ("printf %s <S>", "<S>"),
        ("printf %s a<S>b", "a<S>b"),
        (#"printf %s "Bearer <S>x""#, "Bearer <S>x"),
        ("printf %s 'Bearer <S>x'", "Bearer <S>x"),
        (#"printf %s $'t\'q <S>'"#, "t'q <S>"),
        (#"printf %s "it's $(printf %s 'in <S>') out""#, "it's in <S> out"),
        (#"printf %s \'<S>"#, "'<S>"),
        ("# don't stop\nprintf %s <S>", "<S>"),
        ("cat <<EOF\nk='<S>'\nEOF", "k='<S>'\n"),
        ("U=me; cat <<EOF\nuser=${U}\nt=<S>\nEOF", "user=me\nt=<S>\n"),
        ("(printf '' casefile; printf %s <S>)", "<S>"),
        ("cat <<-EOF\n\tk=<S>\n\tEOF\nprintf %s '<S>'", "k=<S>\n<S>"),
        ("(printf %s '<S>'); printf %s <S>", "<S><S>"),
        ("printf '%s|' My\\ #1 '<S>'", "My #1|<S>|"),
        (#"cat <<'EOF' | sh"# + "\nprintf %s \"$VELA_SECRET_1\"\nEOF", "<S>"),
    ]

    @Test("各种引号里都拿到原值,命令行里看不到真值(真的 sh 与 zsh 跑)", arguments: ["/bin/sh", "/bin/zsh"])
    func realShells(shell: String) async throws {
        let (masker, ref) = try await masker()
        for command in Self.commands {
            let scripts = SecretScripts(masker: masker) { command, environment, _, timeout in
                #expect(!command.contains(Self.secret))
                let process = try SystemProcess(executable: shell, arguments: ["-c", command], environment: environment, mergeOutput: true)
                let output = try await process.output(within: timeout)
                return ScriptResult(exitCode: output.exitCode, output: output.stdout)
            }
            let result = try await scripts.run(command: command.written.replacingOccurrences(of: "<S>", with: ref.text), timeout: .seconds(60))
            #expect(result.output == command.prints.replacingOccurrences(of: "<S>", with: Self.secret), "写法:\(command.written)")
        }
    }

    @Test("产品用的那条路(登录 shell、沙箱):环境变量带得到,没有引用的命令里没有它")
    func productShell() async throws {
        let (masker, ref) = try await masker()
        let scripts = SecretScripts(masker: masker, shell: ShellScriptRunner(shell: "/bin/zsh"))
        #expect(try await scripts.run(command: "printf %s '\(ref.text)'", timeout: .seconds(60)).output.hasSuffix(Self.secret))
        #expect(try await scripts.run(command: "env | grep -c VELA_SEC; true", timeout: .seconds(60)).output.hasSuffix("0\n"))
    }

    @Test("带引号的 heredoc 里换不了:不执行,告诉模型改读环境变量")
    func quotedHeredoc() async throws {
        let (masker, ref) = try await masker()
        let scripts = SecretScripts(masker: masker) { _, _, _, _ in Issue.record("不该执行"); return ScriptResult(exitCode: 0, output: "") }
        let result = await RunScriptTool(runner: scripts).execute(ToolCall(name: "run_script", args: ["command": "python3 - <<'PY'\nk='\(ref.text)'\nPY"]))
        #expect(!result.ok)
        #expect(result.detail.contains("os.environ") && result.detail.contains("VELA_SECRET_1"))
    }

    /// 引号到哪为止说不准的写法:宁可不执行。换错了,命令拿到的是变量名本身,还不报错
    private static let unsure: [String] = [
        #""`printf %s '<S>'`""#, "`printf %s <S>`", "x=$((1<<4))\nprintf %s '<S>'", "((x=1<<4))\nprintf %s '<S>'",
        "cat <<EOF\n$(printf %s '<S>')\nEOF", "cat <<EOF\n\\<S>\nEOF", #""$(case a in a) printf %s '<S>';; esac)""#,
        #""a\<S>""#, #"printf %s \<S>"#, #""${x:-'<S>'}""#, #"printf %s ${x%\'} '<S>'"#, "cat <<'E F'\n<S>\nE F", "x=$[1<<4]\nprintf %s '<S>'",
        "echo a\\\n#bar '<S>'", "x=$(cat <<EOF\nhi\nEOF)\nprintf %s '<S>'", "echo x # <S>",
        "x=$(cat <<EOF\nhi\nEOF)\nprintf %s '<S>'\ncat <<EOF\nx\nEOF",
        "x=$(cat <<-EOF\n\thi\n\tEOF)\nprintf %s '<S>'\ncat <<EOF\nx\nEOF", "\"$(case\\\n a in a) printf %s '<S>';; esac)\"",
    ]

    @Test("说不准的写法不执行,告诉模型改用环境变量", arguments: unsure)
    func refusesUnsure(written: String) throws {
        #expect(throws: (any Error).self) { try ShellSecretRewriter.rewrite(written.replacingOccurrences(of: "<S>", with: "⟦secret:1⟧")) }
    }

    @Test("说不准的写法里没有引用、或引用在它前面:照常")
    func unsureWithoutReference() throws {
        for written in Self.unsure {
            let plain = written.replacingOccurrences(of: "<S>", with: "x")
            #expect(try ShellSecretRewriter.rewrite(plain) == plain)
        }
        #expect(try ShellSecretRewriter.rewrite("printf %s ⟦secret:1⟧; echo `date` $((1<<4))") == #"printf %s "${VELA_SECRET_1}"; echo `date` $((1<<4))"#)
    }

    @Test("里层还要再解析一遍的命令:密钥带特殊字符的不执行,全是普通字的照常")
    func parsedTwice() async throws {
        let vault = InMemoryVault()
        let risky = try await vault.store("$(echo${IFS}INJECTED)", label: "测试")
        let plain = try await vault.store("Tr0ub4dor-3x", label: "测试")
        let scripts = SecretScripts(masker: SecretMasker(vault: vault), shell: ShellScriptRunner(shell: "/bin/zsh"))
        for command in ["sh -c 'echo login <S>'", "/bin/bash <<EOF\necho <S>\nEOF", "ssh host 'x <S>'", "eval \"echo <S>\"",
                        "trap 'echo <S>' EXIT", "$SHELL -c 'echo <S>'", ". <(echo '<S>')"] {
            await #expect(throws: ShellSecretRewriter.Refused(ref: risky, reason: .parsedAgain)) {
                _ = try await scripts.run(command: command.replacingOccurrences(of: "<S>", with: risky.text), timeout: .seconds(60))
            }
        }
        #expect(try await scripts.run(command: "sh -c 'echo login \(plain.text)'", timeout: .seconds(60)).output.hasSuffix("login Tr0ub4dor-3x\n"))
        #expect(!SecretScripts.isInert("ab1@cd2x"))
        for command in ["docker build . --build-arg TOKEN='x'", "find . -name a", "rsync -a . b", "git add . && git status", "curl --data source='x' u"] {
            #expect(!SecretScripts.parsesAgain(command), "\(command)")
        }
        for command in ["a; . ./env", "source ./env", "if . ./env; then x; fi", "{ . ./env; }"] {
            #expect(SecretScripts.parsesAgain(command), "\(command)")
        }
        #expect(!SecretScripts.parsesAgain("curl -H 'x' https://a.sh.example/finish | tee push.sh_log"))
    }

    @Test("只是提到变量名、金库里没有:照常跑")
    func mentionsVariable() async throws {
        let scripts = SecretScripts(masker: SecretMasker(vault: InMemoryVault())) { command, environment, _, _ in
            #expect(environment.isEmpty)
            return ScriptResult(exitCode: 0, output: command)
        }
        #expect(try await scripts.run(command: "grep -rn VELA_SECRET_7 docs", timeout: .seconds(1)).output == "grep -rn VELA_SECRET_7 docs")
    }

    @Test("输出先换再截尾:私钥的 BEGIN 被截掉、令牌只剩尾巴,都不会原样露出来;后台命令同理")
    func masksBeforeCutting() async throws {
        let lines = (0..<50).map { "Mj\($0)" + String(repeating: "aB3dE5gH", count: 7) }
        let pem = (["-----BEGIN OPENSSH PRIVATE KEY-----"] + lines + ["-----END OPENSSH PRIVATE KEY-----"]).joined(separator: "\n")
        let token = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"
        for output in [pem, token + String(repeating: "。", count: 1_976)] {
            let scripts = SecretScripts(masker: SecretMasker(vault: InMemoryVault())) { _, _, _, _ in ScriptResult(exitCode: 0, output: output) }
            let detail = await RunScriptTool(runner: scripts).execute(ToolCall(name: "run_script", args: ["command": "cat x"])).detail
            #expect(!detail.contains("aB3dE5gH") && !detail.contains("MnOpQrStUv"))
            let jobs = ScriptJobs(runner: scripts)
            guard case .finished(_, let background) = await jobs.wait(await jobs.start("cat x"), for: .seconds(60)) else { Issue.record("没跑完"); continue }
            #expect(!background.contains("aB3dE5gH") && !background.contains("MnOpQrStUv"))
        }
    }

    @Test("命令里的密钥不在了:不执行")
    func scriptMissing() async throws {
        let scripts = SecretScripts(masker: SecretMasker(vault: InMemoryVault())) { _, _, _, _ in
            Issue.record("不该执行"); return ScriptResult(exitCode: 0, output: "")
        }
        await #expect(throws: SecretGone(refs: [SecretRef(id: 4)!])) {
            _ = try await scripts.run(command: "echo ⟦secret:4⟧", timeout: .seconds(1))
        }
    }

    @Test("没有引用的命令一个字不改", arguments: ["echo 'a' \"b\" $(date) # it's", "cat <<'E'\nx\nE\n", "echo ⟦secret:x⟧ ⟦"])
    func untouchedCommands(command: String) throws {
        #expect(try ShellSecretRewriter.rewrite(command) == command)
    }
}

import AgentCore
import CommonTools
import Foundation
import ProcessRunner
import SecretVault
import Testing
@testable import Vela

/// 引用在动手的那一刻换回真值(ADR-0040)
@Suite("执行时填回密钥", .timeLimit(.minutes(1)))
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
        ("cat <<-EOF\n\tk=<S>\n\tEOF\nprintf %s '<S>'", "k=<S>\n<S>"),
        ("(printf %s '<S>'); printf %s <S>", "<S><S>"),
        (#"cat <<'EOF' | sh"# + "\nprintf %s \"$VELA_SECRET_1\"\nEOF", "<S>"),
    ]

    @Test("各种引号里都拿到原值,命令行里看不到真值(真的 sh 与 zsh 跑)", arguments: ["/bin/sh", "/bin/zsh"])
    func realShells(shell: String) async throws {
        let (masker, ref) = try await masker()
        for command in Self.commands {
            let scripts = SecretScripts(masker: masker) { command, environment, timeout in
                #expect(!command.contains(Self.secret))
                let process = try SystemProcess(executable: shell, arguments: ["-c", command], environment: environment, mergeOutput: true)
                let output = try await process.output(within: timeout)
                return ScriptResult(exitCode: output.exitCode, output: output.stdout)
            }
            let result = try await scripts.run(command: command.written.replacingOccurrences(of: "<S>", with: ref.text), timeout: .seconds(10))
            #expect(result.output == command.prints.replacingOccurrences(of: "<S>", with: Self.secret), "写法:\(command.written)")
        }
    }

    @Test("产品用的那条路(登录 shell、沙箱):环境变量带得到,没有引用的命令里没有它")
    func productShell() async throws {
        let (masker, ref) = try await masker()
        let scripts = SecretScripts(masker: masker, shell: ShellScriptRunner(shell: "/bin/zsh"))
        #expect(try await scripts.run(command: "printf %s '\(ref.text)'", timeout: .seconds(20)).output.hasSuffix(Self.secret))
        #expect(try await scripts.run(command: "env | grep -c VELA_SEC; true", timeout: .seconds(20)).output.hasSuffix("0\n"))
    }

    @Test("带引号的 heredoc 里换不了:不执行,告诉模型改读环境变量")
    func quotedHeredoc() async throws {
        let (masker, ref) = try await masker()
        let scripts = SecretScripts(masker: masker) { _, _, _ in Issue.record("不该执行"); return ScriptResult(exitCode: 0, output: "") }
        let result = await RunScriptTool(runner: scripts).execute(ToolCall(name: "run_script", args: ["command": "python3 - <<'PY'\nk='\(ref.text)'\nPY"]))
        #expect(!result.ok)
        #expect(result.detail.contains("VELA_SECRET_1"))
    }

    @Test("命令里的密钥不在了:不执行")
    func scriptMissing() async throws {
        let scripts = SecretScripts(masker: SecretMasker(vault: InMemoryVault())) { _, _, _ in Issue.record("不该执行"); return ScriptResult(exitCode: 0, output: "") }
        await #expect(throws: SecretGone(refs: [SecretRef(id: 4)!])) {
            _ = try await scripts.run(command: "echo ⟦secret:4⟧", timeout: .seconds(1))
        }
    }

    @Test("没有引用的命令一个字不改", arguments: ["echo 'a' \"b\" $(date) # it's", "cat <<'E'\nx\nE\n", "echo ⟦secret:x⟧ ⟦"])
    func untouchedCommands(command: String) throws {
        #expect(try ShellSecretRewriter.rewrite(command) == command)
    }
}

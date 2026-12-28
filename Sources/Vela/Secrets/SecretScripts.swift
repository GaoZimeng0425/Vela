import CommonTools
import Foundation
import SecretVault

/// 跑命令时的引用走环境变量(ADR-0040 第 3 节第 5 条):命令里的 `⟦secret:N⟧` 换成取 `VELA_SECRET_N` 的写法,
/// 真值只放进这个子进程的环境,起 shell 的命令行里看不到。前台命令与放后台的命令都经它。
/// 输出也在这里换:工具只留输出的末尾,截完再认,私钥块的 BEGIN 行、令牌的前缀就没了。
struct SecretScripts: ScriptRunning {
    let masker: SecretMasker
    /// 真的去跑:命令、额外的环境变量、放开写的目录、时限
    typealias Run = @Sendable (_ command: String, _ environment: [String: String], _ writeFolders: [String],
                               _ timeout: Duration) async throws -> ScriptResult
    let run: Run

    init(masker: SecretMasker, shell: ShellScriptRunner) {
        self.init(masker: masker) { try await shell.run(command: $0, environment: $1, writeFolders: $2, timeout: $3) }
    }

    init(masker: SecretMasker, run: @escaping Run) {
        self.masker = masker
        self.run = run
    }

    func run(command: String, timeout: Duration) async throws -> ScriptResult {
        try await run(command: command, writeFolders: [], timeout: timeout)
    }

    func run(command: String, writeFolders: [String], timeout: Duration) async throws -> ScriptResult {
        let refs = SecretRef.all(in: command)
        var environment = await namedVariables(in: command)
        guard !refs.isEmpty else { return await masked(try await run(command, environment, writeFolders, timeout)) }
        let rewritten = try ShellSecretRewriter.rewrite(command)
        switch await masker.values(of: refs) {
        case .missing(let gone): throw SecretGone(refs: gone)
        case .found(let values):
            if Self.parsesAgain(command), let risky = refs.first(where: { !Self.isInert(values[$0] ?? "") }) {
                throw ShellSecretRewriter.Refused(ref: risky, reason: .parsedAgain)
            }
            for (ref, value) in values { environment[ShellSecretRewriter.variable(for: ref)] = value }
            return await masked(try await run(rewritten, environment, writeFolders, timeout))
        }
    }

    private func masked(_ result: ScriptResult) async -> ScriptResult {
        ScriptResult(exitCode: result.exitCode, output: await masker.mask(result.output))
    }

    /// 命令里直接写了变量名的(脚本自己读)。只是提到、金库里没有的不管:搜代码时也会写到这个名字
    private func namedVariables(in command: String) async -> [String: String] {
        var found: [String: String] = [:]
        for match in command.matches(of: /VELA_SECRET_([0-9]{1,18})/) {
            guard let ref = Int(match.1).flatMap(SecretRef.init(id:)), let value = await masker.value(of: ref) else { continue }
            found[ShellSecretRewriter.variable(for: ref)] = value
        }
        return found
    }

    /// 命令里有没有会把参数当代码再解析一遍的(`sh -c`、`ssh`、`eval`、`trap`、`$SHELL`、`python3 -c`…):密钥展开之后再过一遍解析,
    /// 里面的 `$`、引号会变样,`$(…)` 会真的执行
    static func parsesAgain(_ command: String) -> Bool {
        command.firstMatch(of: /(^|[^A-Za-z0-9_.\-])((ba|z|da|k|c|tc|fi)?sh|ssh|eval|trap|\$\{?SHELL\}?|su|osascript|python[0-9.]*|perl|ruby|node|php|awk|xargs|watch|parallel)($|[^A-Za-z0-9_\-])/) != nil
            // `. 文件` 与 `source 文件` 只在命令开头才是;`docker build .`、`--data source=…` 不是
            || command.firstMatch(of: /(^|[\n;&|(]|\{\s|\b(if|then|do|else|while|until)\s)\s*(\.|source)\s/) != nil
    }

    /// 只有这些字的密钥,再解析几遍都还是它自己(没有 @ 与 %:Perl、printf 会展开)
    static func isInert(_ value: String) -> Bool {
        value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.+=/:,".contains($0)) }
    }
}

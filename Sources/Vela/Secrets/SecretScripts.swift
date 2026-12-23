import CommonTools
import Foundation
import SecretVault

/// 跑命令时的引用走环境变量(ADR-0040 第 3 节第 5 条):命令里的 `⟦secret:N⟧` 换成取 `VELA_SECRET_N` 的写法,
/// 真值只放进这个子进程的环境,命令行里看不到。前台命令与放后台的命令都经它。
struct SecretScripts: ScriptRunning {
    let masker: SecretMasker
    /// 真的去跑:命令、额外的环境变量、时限
    let run: @Sendable (_ command: String, _ environment: [String: String], _ timeout: Duration) async throws -> ScriptResult

    init(masker: SecretMasker, shell: ShellScriptRunner) {
        self.init(masker: masker) { try await shell.run(command: $0, environment: $1, timeout: $2) }
    }

    init(masker: SecretMasker,
         run: @escaping @Sendable (_ command: String, _ environment: [String: String], _ timeout: Duration) async throws -> ScriptResult) {
        self.masker = masker
        self.run = run
    }

    func run(command: String, timeout: Duration) async throws -> ScriptResult {
        let refs = Self.refs(in: command)
        guard !refs.isEmpty else { return try await run(command, [:], timeout) }
        let rewritten = try ShellSecretRewriter.rewrite(command)
        switch await masker.values(of: refs) {
        case .missing(let gone): throw SecretGone(refs: gone)
        case .found(let values):
            let environment = Dictionary(uniqueKeysWithValues: values.map { (ShellSecretRewriter.variable(for: $0), $1) })
            return try await run(rewritten, environment, timeout)
        }
    }

    /// 命令里要用到的:写成引用的,与直接写环境变量名的(heredoc 里的脚本自己读)
    static func refs(in command: String) -> [SecretRef] {
        let named = command.matches(of: /VELA_SECRET_([0-9]{1,18})/).compactMap { Int($0.1).flatMap(SecretRef.init(id:)) }
        var seen = Set<SecretRef>()
        return (SecretRef.all(in: command) + named).filter { seen.insert($0).inserted }
    }
}

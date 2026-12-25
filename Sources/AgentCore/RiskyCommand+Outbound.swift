import Foundation

/// 改写远端、往外传与碰凭据
extension RiskyCommand {
    static func changesRemote(_ program: String, _ arguments: [String]) -> Bool {
        let named = arguments.filter { !$0.hasPrefix("-") }.map { $0.lowercased() }
        switch program {
        case "gh": return ghChangesRemote(named)
        case "kubectl": return named.prefix(5).contains("delete") // `--context x -n y delete`
        case "npm", "pnpm", "yarn", "cargo": return named.prefix(3).contains("publish")
        default: return false
        }
    }

    private static let ghReading: Set<String> = ["list", "view", "download"]

    private static func ghChangesRemote(_ named: [String]) -> Bool {
        if named.prefix(3).contains(where: { $0 == "delete" || $0.hasPrefix("delete-") }) { return true }
        if ghVerb("pr", named) == "merge" { return true }
        return ghVerb("release", named).map { !ghReading.contains($0) } == true
    }

    /// `gh 对象 动词` 里的动词;对象前可能有 `-R 仓库`
    private static func ghVerb(_ object: String, _ named: [String]) -> String? {
        guard let index = named.prefix(3).firstIndex(of: object), index + 1 < named.count else { return nil }
        return named[index + 1]
    }

    private static let sendingPrograms: Set<String> = ["scp", "sftp", "nc", "socat", "ssh", "security"]

    static func sendsOut(_ segment: CommandSegment) -> Bool {
        let program = segment.program
        let arguments = segment.arguments
        if sendingPrograms.contains(program) { return true }
        switch program {
        // 参数里带命令替换:别处读到的东西能拼进网址带出去
        case "curl": return segment.substitution || curlSends(arguments)
        case "wget":
            return segment.substitution || changesMethod(arguments, "--method")
                || arguments.contains { $0.hasPrefix("--post-") || $0.hasPrefix("--body-") }
        case "rsync": return arguments.contains(where: isRemotePath)
        case "gh": return ghSends(arguments)
        default: return false
        }
    }

    private static func isRemotePath(_ word: String) -> Bool {
        word.range(of: #"^(rsync://|[^-/][^/]*:)"#, options: .regularExpression) != nil
    }

    private static func ghSends(_ arguments: [String]) -> Bool {
        let named = arguments.filter { !$0.hasPrefix("-") }.map { $0.lowercased() }
        if let verb = ghVerb("gist", named), !ghReading.contains(verb) { return true }
        guard named.first == "api" else { return false }
        let explicit = ["-X", "--method"]
        if arguments.contains(where: { word in explicit.contains { word.hasPrefix($0) } }) {
            return changesMethod(arguments, "--method") || changesMethod(arguments, "-X")
        }
        // 带字段不写方法时,gh 自己按 POST 发
        return arguments.contains { word in
            ["-f", "-F", "--field", "--raw-field", "--input"].contains { word.hasPrefix($0) }
        }
    }

    private static let curlUploadOptions = ["--data", "--form", "--upload-file", "--json"]
    /// 后面跟值的短选项:连写里遇到它,剩下的字母是它的值
    private static let curlValueFlags: Set<Character> = Set("oHAeubcwmxKCrEDyYzPQtU")

    private static func curlSends(_ arguments: [String]) -> Bool {
        if arguments.contains(where: { word in curlUploadOptions.contains { word.hasPrefix($0) } }) { return true }
        if changesMethod(arguments, "--request") { return true }
        for (index, word) in arguments.enumerated() where word.hasPrefix("-") && !word.hasPrefix("--") {
            let letters = word.dropFirst()
            for position in letters.indices {
                let letter = letters[position]
                if "dFT".contains(letter) { return true }
                if letter == "X" {
                    let attached = String(letters[letters.index(after: position)...])
                    let method = attached.isEmpty ? arguments.dropFirst(index + 1).first ?? "" : attached
                    if method.uppercased() != "GET" { return true }
                    break
                }
                if curlValueFlags.contains(letter) { break }
            }
        }
        return false
    }

    private static func changesMethod(_ arguments: [String], _ option: String) -> Bool {
        for (index, word) in arguments.enumerated() where word == option || word.hasPrefix(option + "=") {
            let method = word == option ? arguments.dropFirst(index + 1).first ?? "" : String(word.dropFirst(option.count + 1))
            if method.uppercased() != "GET" { return true }
        }
        return false
    }

    /// 凭据目录与 `.env` 文件;样例文件(`.env.example` 等)不算
    static func namesCredentials(_ word: String) -> Bool {
        let folders = #"(^|[/~=:@])(\.ssh|\.aws|\.gnupg|\.netrc|keychains)($|/)"#
        let dotenv = #"(^|[/=:@])\.env(\.(?!example|sample|template)[A-Za-z0-9_-]+)*$"#
        return [folders, dotenv].contains { word.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}

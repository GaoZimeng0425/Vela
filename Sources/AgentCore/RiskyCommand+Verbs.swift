import Foundation

/// 按「动词」认的几张表:改远端的、改系统的、装包与跑容器的。取动词一律先跳过选项(连它的值)
extension RiskyCommand {
    /// 各程序排在子命令前面、后面单独跟一个值的选项
    private static let valueOptions: [String: Set<String>] = [
        "kubectl": ["-n", "--namespace", "--context", "--kubeconfig", "--cluster", "--user", "-s", "--server"],
        "helm": ["-n", "--namespace", "--kube-context", "--kubeconfig"],
        "aws": ["--profile", "--region", "--endpoint-url", "--output", "--ca-bundle"],
        "docker": ["-H", "--host", "--context", "--config", "-l", "--log-level", "-f", "--file", "-p",
                   "--project-name", "--profile", "--env-file", "--project-directory", "--builder"],
        "gh": ["-R", "--repo", "--hostname"],
        "gsutil": ["-o", "-h", "-u"],
        "rclone": ["--config"],
        "vercel": ["--token", "--cwd", "--scope", "-t", "-S"],
        "wrangler": ["-c", "--config", "-e", "--env", "--cwd"],
        "yarn": ["--cwd"],
    ]

    /// 不带选项(与它们的值)的词,转小写
    static func positional(_ program: String, _ arguments: [String]) -> [String] {
        let aliases = ["podman": "docker", "docker-compose": "docker", "flyctl": "fly"]
        let valued = valueOptions[aliases[program] ?? program] ?? []
        var words: [String] = []
        var skips = false
        for word in arguments {
            if skips {
                skips = false
            } else if word.hasPrefix("-") {
                skips = valued.contains(word)
            } else {
                words.append(word.lowercased())
            }
        }
        return words
    }

    /// 动词序列出现在开头附近:认不得的带值选项会把它往后挤一两位
    private static func has(_ path: [String], in words: [String]) -> Bool {
        (0..<3).contains { words.dropFirst($0).starts(with: path) }
    }

    private static let deploying = ["apply", "deploy", "destroy"].map { [$0] }
    private static let copying = ["cp", "copy", "mv", "move", "moveto", "copyto", "purge", "sync", "delete", "deletefile"]
        .map { [$0] }

    /// 改远端的动词(`gh` 的删除、release,`kubectl delete`,发布包另在 `changesRemote`)
    private static let remoteVerbs: [String: [[String]]] = [
        "gh": [["secret", "set"], ["secret", "delete"], ["secret", "remove"], ["ssh-key", "add"], ["ssh-key", "delete"],
               ["variable", "set"], ["variable", "delete"]],
        "kubectl": ["apply", "drain", "scale", "replace", "patch", "delete"].map { [$0] },
        "helm": ["install", "upgrade", "delete", "uninstall"].map { [$0] },
        "docker": [["rmi"], ["push"], ["image", "push"], ["image", "rm"], ["compose", "push"]],
        "podman": [["rmi"], ["push"], ["image", "push"], ["image", "rm"], ["compose", "push"]],
        "aws": ["cp", "mv", "rm", "sync"].map { ["s3", $0] },
        "gsutil": copying, "rclone": copying,
        "terraform": deploying, "vercel": deploying, "wrangler": deploying, "netlify": deploying,
        "fly": deploying, "flyctl": deploying,
    ]

    static func changesRemoteByVerb(_ program: String, _ arguments: [String]) -> Bool {
        let words = positional(program, arguments)
        // `helm plugin install`、`helm repo add` 动的是本机的 helm
        if program == "helm", ["plugin", "repo"].contains(words.first ?? "") { return false }
        if remoteVerbs[program]?.contains(where: { has($0, in: words) }) == true { return true }
        switch program {
        case "vercel": return arguments.contains("--prod") // 不写 deploy 也是部署
        case "gh":
            if has(["repo", "create"], in: words) { return arguments.contains("--push") }
            return has(["repo", "sync"], in: words) && arguments.contains("--force")
        case "docker", "podman", "docker-compose":
            if arguments.contains("--push") { return true }
            let down = program == "docker-compose" ? words.first == "down" : has(["compose", "down"], in: words)
            return down && arguments.contains { $0 == "-v" || $0 == "--volumes" }
        default:
            return false
        }
    }

    /// 包运行器(`npx`、`pnpm dlx / exec`、`yarn dlx`、`bunx`)里面跑的那一条;版本后缀 `@3` 去掉
    static func runByPackageRunner(_ segment: CommandSegment) -> CommandSegment? {
        let arguments = segment.arguments
        var rest: ArraySlice<String>
        switch segment.program {
        case "npx", "bunx", "pnpx": rest = arguments[...]
        case "npm", "pnpm", "yarn", "bun":
            guard let verb = arguments.prefix(4).firstIndex(where: { ["dlx", "exec", "x"].contains($0) }) else { return nil }
            rest = arguments[(verb + 1)...]
        default: return nil
        }
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst(["-p", "--package", "-c", "--call"].contains(word) ? 2 : 1)
        }
        guard let first = rest.first else { return nil }
        let version = first.dropFirst().firstIndex(of: "@")
        let name = version.map { String(first[..<$0]) } ?? first
        return CommandSegment(words: [name] + rest.dropFirst(), piped: false, hereString: false, processInput: false,
                              substitution: segment.substitution, substitutedProgram: false)
    }

    /// `git push <地址>`:推到命令里直接写的地方,按外传认
    static func pushesToAddress(_ arguments: [String]) -> Bool {
        guard let call = gitCall(arguments), call.verb == "push" else { return false }
        let address = #"^(--repo=)?([a-z][a-z0-9+.-]*://|[^/:@\s-][^/:@\s]*@[^/:\s]+:)"#
        return call.rest.contains { $0.range(of: address, options: .regularExpression) != nil }
    }

    // MARK: 改系统

    static func changesSystem(_ program: String, _ arguments: [String]) -> Bool {
        switch program {
        case "crontab": return arguments != ["-l"]
        case "launchctl": return !["list", "print", "print-disabled", "blame"].contains(arguments.first ?? "")
        case "defaults": return ["write", "delete", "import", "rename"].contains(defaultsCall(arguments).verb)
        case "xattr":
            let clears = arguments.contains { CommandSegment.isShortFlag($0, containing: "c") }
            let drops = arguments.contains { CommandSegment.isShortFlag($0, containing: "d") }
            return clears || (drops && arguments.contains("com.apple.quarantine"))
        case "plutil": return arguments.contains { ["-replace", "-insert", "-remove"].contains($0) }
        case "plistbuddy": return writesPlist(arguments)
        case "brew":
            let words = positional(program, arguments)
            return words.first == "services" && ["start", "restart", "stop"].contains(words.dropFirst().first ?? "")
        default: return false
        }
    }

    /// `-c Set / Add / Delete`;不带 `-c` 是从标准输入读指令,当写
    private static func writesPlist(_ arguments: [String]) -> Bool {
        let commands = arguments.indices.filter { arguments[$0] == "-c" }.compactMap { arguments.dropFirst($0 + 1).first }
        guard !commands.isEmpty else { return true }
        return commands.contains { command in
            ["set", "add", "delete"].contains(command.lowercased().split(separator: " ").first.map(String.init) ?? "")
        }
    }

    // MARK: git

    private static let gitValueOptions: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace"]

    /// 跳过全局选项后的子命令与它后面的
    static func gitCall(_ arguments: [String]) -> (verb: String, rest: [String])? {
        var rest = arguments[...]
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst(gitValueOptions.contains(word) ? 2 : 1)
        }
        return rest.first.map { ($0.lowercased(), Array(rest.dropFirst())) }
    }

    /// 只读的 `git remote`、`git config`、`gh api`:不算装包、改设置
    static func onlyQueries(_ program: String, _ arguments: [String]) -> Bool {
        if program == "gh" {
            return positional(program, arguments).first == "api" && !ghAPIWrites(arguments)
        }
        guard program == "git", !arguments.contains(where: CommandTables.isDangerousOption),
              let call = gitCall(arguments) else { return false }
        switch call.verb {
        case "remote":
            let verb = call.rest.first { !$0.hasPrefix("-") }
            return verb == nil || verb == "show" || verb == "get-url"
        case "config":
            return call.rest.contains { ["--get", "--get-all", "--get-regexp", "--list", "-l"].contains($0) }
        default: return false
        }
    }

    /// 写方法(连写的 `-XDELETE` 一样),或没写方法但带了字段(gh 自己按 POST 发)
    static func ghAPIWrites(_ arguments: [String]) -> Bool {
        let methods = arguments.indices.compactMap { index -> String? in
            let word = arguments[index]
            if word == "-X" || word == "--method" { return arguments.dropFirst(index + 1).first ?? "" }
            if word.hasPrefix("--method=") { return String(word.dropFirst("--method=".count)) }
            guard word.hasPrefix("-X") else { return nil }
            return String(word.dropFirst(2).drop { $0 == "=" })
        }
        if !methods.isEmpty { return methods.contains { $0.uppercased() != "GET" } }
        return arguments.contains { word in
            ["-f", "-F", "--field", "--raw-field", "--input"].contains { word.hasPrefix($0) }
        }
    }

    // MARK: 装包、跑容器

    static func installsOrRuns(_ program: String, _ arguments: [String]) -> Bool {
        let words = positional(program, arguments)
        switch program {
        case "docker", "podman":
            return words.first == "compose" && ["up", "run", "exec"].contains(words.dropFirst().first ?? "")
        case "docker-compose": return ["up", "run", "exec"].contains(words.first ?? "")
        case "yarn": return words.isEmpty && arguments.contains("--cwd")
        case "deno":
            let remote = arguments.contains { $0.contains("://") || $0.hasPrefix("npm:") || $0.hasPrefix("jsr:") }
            return words.first == "install" || (["run", "x"].contains(words.first ?? "") && remote)
        case "code", "code-insiders", "cursor", "codium":
            return arguments.contains { $0.hasPrefix("--install-extension") }
        default:
            guard program.range(of: #"^pip\d*(\.\d+)?$"#, options: .regularExpression) != nil else { return false }
            return ["install", "wheel", "config", "download"].contains(words.first ?? "")
        }
    }
}

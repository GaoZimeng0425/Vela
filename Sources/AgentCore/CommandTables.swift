import Foundation

/// 命令归类要用的几张表(ADR-0025 第 9 节):哪些是装包、下载下来就跑、进容器执行、改配置,
/// 哪些 git 写法丢弃未提交的改动、改写共享历史、删引用。用户 2026-12-14 逐条定过:这些不跟着普通命令一起放
enum CommandTables {
    /// 本身就去执行别的代码或程序的(作别的程序的子命令出现时用)
    static let runners: Set<String> = [
        // shell
        "bash", "sh", "zsh", "dash", "ksh", "mksh", "fish", "csh", "tcsh", "rc",
        // 解释器(python 按前缀认,python3、python3.12 都算)
        "perl", "ruby", "php", "lua", "luajit", "tclsh", "wish", "expect", "node", "nodejs", "deno", "bun",
        "julia", "rscript", "r", "gdb", "lldb", "awk", "gawk",
        // 交互式解释器与 shell,常以别的程序的子命令出现:brew irb、dotnet fsi、swift repl、git shell、docker attach、kubectl debug
        "irb", "fsi", "repl", "shell", "attach", "debug",
        // 脚本宿主
        "osascript", "shortcuts", "automator",
        // 再起别的程序的包装、下载下来就跑的包运行器
        "env", "xargs", "eval", "exec", "source", "nohup", "time", "nice", "sudo", "doas", "watch", "open",
        "launchctl", "npx", "uvx", "pipx", "bunx", "parallel",
    ]

    static func isRunner(_ word: String) -> Bool {
        let program = word.lowercased()
        return program.hasPrefix("python") || runners.contains(program)
    }

    /// 子命令有意义的多词命令
    static let families: Set<String> = [
        "git", "gh", "hub", "svn", "hg", "brew", "npm", "pnpm", "yarn",
        "cargo", "go", "pip", "pip3", "gem", "composer", "dotnet",
        "docker", "podman", "kubectl", "helm", "swift",
    ]

    /// 这一层子命令是不是装包、下载下来就跑、起服务、改配置或清单、再起别的命令的:
    /// - 解释器与再起别的程序的(`runners`):`docker exec`、`kubectl exec`、`pnpm node`、`brew ruby`;
    /// - 下载下来就跑的、调插件的(`downloadsAndRuns`):`npm x`、`pnpm dlx`、`npm explore`、`swift package plugin`;
    /// - 起服务、开监听的(`serves`):`git daemon`、`kubectl proxy`、`gem server`;
    /// - 包管理器里装包、拉更新、改配置的(`packageManagerVerbs`):装什么由参数定,装的东西当场跑安装脚本;
    ///   改了配置或清单(`npm config set script-shell`、`npm pkg set scripts.preinstall=…`),之后别的命令也照着跑;
    /// - 分组那一层里再起命令的(`docker compose run <服务> <命令>`),与各家族自己列的(`familyNever`)。
    static func runsOtherCode(_ program: String, _ word: String, inGroup: Bool) -> Bool {
        let subcommand = word.lowercased()
        if isRunner(subcommand) || downloadsAndRuns.contains(subcommand) || serves.contains(subcommand) { return true }
        if inGroup && subcommand == "run" { return true }
        let installsPackages = packageManagers.contains(program) || inGroup
        if installsPackages && packageManagerVerbs.contains(where: { subcommand == $0 || subcommand.hasPrefix($0 + "-") }) {
            return true
        }
        return familyNever[program]?.contains(subcommand) == true
    }

    /// 下载下来就跑的子命令(与 npx 同一件事),与调插件的
    private static let downloadsAndRuns: Set<String> = ["x", "dlx", "bx", "explore", "plugin"]

    /// 起服务、开监听口的:和 shell 一样是常驻的、之后别的连接进来说了算
    private static let serves: Set<String> = ["daemon", "server", "serve", "proxy"]

    /// 装包的家族:里面 `packageManagerVerbs` 那些子命令算装包
    private static let packageManagers: Set<String> = [
        "brew", "npm", "pnpm", "yarn", "bun", "cargo", "go", "pip", "pip3", "gem", "composer", "dotnet",
    ]

    /// 装包、拉更新、改配置的子命令(连字符后的也算:`create-project`);分组那一层里哪个家族都认。
    /// `pkg` 是改 package.json 的:改了生命周期脚本,下一次 install 就跑
    private static let packageManagerVerbs: Set<String> = [
        "install", "ci", "add", "i", "update", "upgrade", "init", "create", "config", "set", "require", "audit", "pkg",
    ]

    /// 这一层只是分组、后面还有一层子命令的(程序名 → 分组子命令)
    static let groups: [String: String] = [
        "swift": "package", "docker": "compose", "podman": "compose", "dotnet": "tool", "gh": "extension",
    ]

    /// 各家族自己要划出去的子命令
    private static let familyNever: [String: Set<String>] = [
        // 去执行别的命令的(bisect run、submodule foreach、filter-branch 的各色 filter),起网页服务的,
        // 改了之后别的 git 命令会照着跑的(config 的 core.fsmonitor、core.pager;remote 的 ext:: 传输)
        "git": ["bisect", "submodule", "filter-branch", "filter-repo", "instaweb", "config", "remote"],
        // `gh workflow run` 免审触发远端流程;`gh api` 拿着用户的令牌发任意请求
        "gh": ["workflow", "api"],
        // `go env -w` 改的设置,之后每次构建都读
        "go": ["env", "get"], "brew": ["bundle", "reinstall", "tap"], "cargo": ["binstall"], "npm": ["clean-install"],
        // 这一层只是前缀,后面还能跟别的子命令:pnpm recursive 在所有子项目里并发跑一条命令,
        // yarn workspace <包> <命令>、yarn global 与 composer global <命令> 各在其作用域里再跑一条;update / upgrade 的别名
        "pnpm": ["up", "recursive", "multi"], "yarn": ["up", "workspace", "global"], "composer": ["global"],
        // pip wheel 当场构建远程地址上的包
        "pip": ["wheel"], "pip3": ["wheel"],
    ]

    /// 选项里已知能把只读子命令变成执行命令、写文件的(按「=」前的名字比;`-fprint` 系按前缀)
    static let dangerousOptions: Set<String> = [
        "--upload-pack", "--receive-pack", "--output", "--open-files-in-pager", "--ext-diff", "--textconv",
        "--exec", "--execdir", "-exec", "-execdir", "-delete", "-ok", "-okdir",
        "--extcmd", "--call", "-x", "-toolexec",
    ]

    /// 选项的名字:按「=」前的部分比(`--output=/tmp/x` 记成 `--output`)
    private static func optionName(_ word: String) -> String {
        word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? word
    }

    /// 短选项连写里的各个字母(`-Dv` 就是 `-D -v`);不是纯字母的短选项返回 nil(`-n5`、`--force`、`-M50%`)
    private static func shortFlags(_ word: String) -> Set<Character>? {
        guard word.range(of: #"^-[A-Za-z]+$"#, options: .regularExpression) != nil else { return nil }
        return Set(word.dropFirst())
    }

    static func isDangerousOption(_ word: String) -> Bool {
        guard word.hasPrefix("-") else { return false }
        let name = optionName(word)
        return dangerousOptions.contains(name) || name.hasPrefix("-fprint")
    }

    /// git 里丢弃未提交的改动、改写共享历史、删除引用的写法(用户 2026-12-14 拍板)。撤销不回来(reflog 里没有),归高危。只管 git——别的工具的删除命令
    /// (`kubectl delete`、`docker rm`)不在这张表里
    private static let gitDiscarding: Set<String> = [
        // 整个子命令都是:删未跟踪的文件;拿别的版本盖掉工作区;清掉不可达的对象(把 reflog 能找回的也清了)
        "clean", "restore", "prune",
    ]

    /// `git stash` 之后丢弃存档的两个
    private static let gitDiscardingNext: [String: Set<String>] = ["stash": ["drop", "clear"]]

    /// 选项:删除引用(`--delete`)、连工作区一起重置(`--hard`)、丢弃改动再切换(`--discard-changes`)、
    /// 整库镜像推送(`--mirror`);强推与强取另有 `--force…`(连字符后的也算:`--force-with-lease`)
    private static let gitDiscardingOptions: Set<String> = ["--delete", "--hard", "--discard-changes", "--mirror"]

    /// 短选项(连写里出现一个就算)。通用的:强推与强取 `-f`、删除引用 `-d` / `-D`(`switch -d` 是游离检出,不算)
    private static let gitDiscardingFlags: Set<Character> = ["f", "d", "D"]

    /// 同一个字母在别的命令里意思不同的,按命令单独认(子命令 → 字母):`branch` 的 `M` / `B` 是强行改名、强行重置,
    /// `C` 是强行覆盖着复制(`diff`、`log` 的 `-M` 是检测重命名);`fetch` / `pull` 的 `P` 是删本地标签
    /// (`log` 的小写 `-p` 是看补丁);`apply` 的 `R` 是反向打补丁,等于撤掉刚打上的未提交改动(`diff -R` 只是把差异倒着显示)
    private static let gitDiscardingFlagsByCommand: [String: Set<Character>] = [
        "branch": ["M", "B", "C"], "fetch": ["P"], "pull": ["P"], "apply": ["R"],
    ]

    /// 同样按命令单独认的长选项:推送里的 `--prune` 会删掉远端多出来的分支(拉取时它只清过时的远端跟踪引用,无害);
    /// `--prune-tags` 删本地标签;`gc --prune=now` 不等宽限期就清对象;`apply --reverse` 同 `-R`
    private static let gitDiscardingOptionsByCommand: [String: Set<String>] = [
        "push": ["--prune"], "fetch": ["--prune-tags"], "pull": ["--prune-tags"], "gc": ["--prune"], "apply": ["--reverse"],
    ]

    /// 以 `+` 或 `:` 开头的引用是强推、删远端分支的写法,推送与拉取里都算
    private static let gitRefspecCommands: Set<String> = ["push", "fetch"]

    static func discardsWork(_ program: String, _ subcommand: String, _ rest: [String]) -> Bool {
        guard program == "git" else { return false }
        if gitDiscarding.contains(subcommand) { return true }
        // 子命令之后第一个不是选项的词(`git stash drop`;选项排在它前后都一样认)
        let next = rest.first { !$0.hasPrefix("-") }?.lowercased() ?? ""
        if gitDiscardingNext[subcommand]?.contains(next) == true { return true }
        if subcommand == "checkout", discardsCheckout(rest) { return true }
        let flags = gitDiscardingFlagsByCommand[subcommand] ?? []
        let options = gitDiscardingOptionsByCommand[subcommand] ?? []
        for word in rest {
            if gitRefspecCommands.contains(subcommand), word.hasPrefix("+") || word.hasPrefix(":") { return true }
            let name = optionName(word)
            if gitDiscardingOptions.contains(name) || name.hasPrefix("--force") || options.contains(name) { return true }
            guard let letters = shortFlags(word) else { continue }
            let common = subcommand == "switch" ? gitDiscardingFlags.subtracting(["d"]) : gitDiscardingFlags
            if !letters.isDisjoint(with: common) || !letters.isDisjoint(with: flags) { return true }
        }
        return false
    }

    /// `git checkout` 只有在建分支(带 `-b`,连写也算)时不算丢弃。分支名和文件名在词面上分不开
    /// (`git checkout Makefile` 既是合法的分支名,也会丢掉 Makefile 未提交的改动,本机实测),所以切分支、游离、回到上一个分支、
    /// 取文件都算高危——要免问切分支,现成的替代是 `git switch`(它不接受路径)。`-B` 是强行重置已有的分支,不算建分支。
    /// 建分支时再跟 `--` 之后的路径、或 `--ours` / `--theirs`,仍然会覆盖工作区,也算
    private static func discardsCheckout(_ rest: [String]) -> Bool {
        let createsBranch = rest.contains { word in (shortFlags(word) ?? []).contains("b") }
        if !createsBranch { return true }
        return rest.contains("--") || rest.contains(where: { $0 == "--ours" || $0 == "--theirs" })
    }
}

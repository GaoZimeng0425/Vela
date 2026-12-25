import Foundation

/// run_script 的命令头(ADR-0025 第 3 节):「始终允许」按命令头记,以后的命令对得上命令头才免问。
/// 两步:先把命令切成词、判它是不是「一条简单命令」,再取命令头。
///
/// 简单命令 = 一条命令,没有拼接与动态写法:只有词与空白,词里不带 shell 会再解释的东西——管道与串联
/// (`|` `&` `;` 换行)、重定向、各种展开(`$` 反引号 反斜杠 `*` `?` `[ ]` `{ }` `~` 命令替换)、括号、注释、
/// 排在最前面的变量赋值(`NAME=value cmd`)都不算;引号里只许字面内容(单引号里全是字面;双引号里 shell 还会再解释
/// `$`、反引号、反斜杠、`!`,带这些的不算)。
/// 不是简单命令的没有命令头:不套用清单,也不给「始终允许」——拆开、转写之后就是另一条命令,面板上看到的管不住它。
///
/// 命令头:
/// - 多词命令(`families`:git、brew、npm……):程序名 + 紧跟其后的子命令,子命令之后的参数与选项不进命令头。
///   跑东西的子命令带上被跑的那一个词(`npm run build`、`docker run ubuntu`);再分一层的带上第三层(`swift package build`);
/// - 其余程序:整条命令(词与词之间压成一个空格)就是命令头——「允许一次 rm」不能变成「任何 rm 都不问」;
/// - 程序名带路径(`./x.sh`、`/bin/bash`)、选项排在子命令前面(`git -C dir status`)的没有命令头;
/// - 命令头不含参数,所以本身就是去执行别的代码的子命令不给(`runners`,以及 `runsOtherCode` 认的那几类);
/// - git 里丢弃未提交的改动、改写共享历史、删除引用的写法不给(`discardsWork`);
/// - 带已知能把只读子命令变成执行命令、写文件的选项(`dangerousOptions`)的没有命令头。
enum ScriptHead {
    /// 切词:词与词之间只有空格、制表,引号里的空白不分词,引号本身留在词里(整条原样还原)。不是简单命令返回 nil
    static func words(in command: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var open = false // 当前词已经开始(空引号 "" 也算一个词)

        func close() {
            guard open else { return }
            words.append(current)
            current = ""
            open = false
        }

        for character in command {
            if let mark = quote {
                if character == mark {
                    quote = nil
                } else if mark == "\"" && isLiveInDoubleQuotes(character) {
                    return nil // 双引号里 shell 还会再解释
                } else if character.isNewline || isInvisible(character) {
                    return nil
                }
                current.append(character)
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                open = true
                current.append(character)
            } else if character == " " || character == "\t" {
                close()
            } else if character.isNewline {
                return nil // 换行 = 另一条命令
            } else if isPlain(character) {
                current.append(character)
                open = true
            } else {
                return nil
            }
        }
        guard quote == nil else { return nil } // 引号没闭合
        close()
        return words.isEmpty ? nil : words
    }

    /// 这条命令的「始终允许」规则;没有命令头、不该给的返回 nil
    static func rule(_ command: String) -> AlwaysRule? {
        guard let words = words(in: command), isProgram(words[0]), !isAssignment(words[0]),
              !isRunner(words[0]) else { return nil }
        let program = words[0].lowercased()
        guard families.contains(program) else {
            let whole = words.joined(separator: " ")
            return AlwaysRule(key: prefix + whole, scope: scope("这一条命令", whole))
        }
        guard words.count >= 2, isSubcommand(words[1]), !runsOtherCode(program, words[1], inGroup: false) else { return nil }
        let subcommand = words[1].lowercased()
        var head = [program, subcommand]
        if subcommand == "run" {
            // 被跑的那一个词(脚本的包、镜像、产品)进命令头:别的脚本、别的镜像不算;带路径的、选项不算
            guard words.count >= 3, isTarget(words[2]) else { return nil }
            head.append(words[2])
        } else if groups[program] == subcommand {
            // 这一层只是分组(swift package、docker compose、dotnet tool):各子命令各记各的。
            // 不带第三个词的不给——`swift package <地址>` 会去装插件,`docker compose` 会进交互
            guard words.count >= 3, isSubcommand(words[2]), !runsOtherCode(program, words[2], inGroup: true) else { return nil }
            head.append(words[2].lowercased())
        }
        let rest = Array(words.dropFirst(head.count))
        // 丢弃未提交的改动、改写共享历史、删除引用的写法撤销不回来:清单里有了命令头也不免问
        if discardsWork(program, subcommand, rest) { return nil }
        guard !rest.contains(where: isDangerousOption) else { return nil }
        return AlwaysRule(key: prefix + head.joined(separator: " "), scope: scope("命令头", head.joined(separator: " ")))
    }

    private static let prefix = AlwaysRule.scriptPrefix

    /// 只记这一条原文的「始终允许」(踩中危险类的命令用):命令头比整条短的给不了,返回 nil
    static func wholeRule(_ command: String) -> AlwaysRule? {
        guard let words = words(in: command), let rule = rule(command) else { return nil }
        let whole = words.joined(separator: " ")
        return rule.key == prefix + whole ? AlwaysRule(key: rule.key, scope: scope("这一条命令", whole)) : nil
    }

    /// 词里不经引号也照字面算的字符:文字与数字(含中文路径)、路径与选项里常见的几个符号(含连字符)。别的(含 `%` `!` `^` `#`)
    /// 一律当作 shell 会再解释:宁可少给,不可错给
    private static func isPlain(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "-._/,:@+=".contains(character)
    }

    /// 双引号里 shell 还会再解释的:变量与命令替换(`$`)、旧式命令替换(反引号)、转义。登录 shell 实测
    /// `echo "A[`whoami`]"` 会执行。`!` 的历史展开只在交互式 shell 里有,Vela 走的是非交互,本来是字面——
    /// 一并拒是宁严勿漏。单引号里全是字面,不用查
    private static func isLiveInDoubleQuotes(_ character: Character) -> Bool {
        character == "$" || character == "`" || character == "\\" || character == "!"
    }

    private static func isInvisible(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            $0.value <= 0x1F || $0.value == 0x7F || $0.properties.generalCategory == .format
        }
    }

    /// 程序名:字母开头的名字,不带路径
    private static func isProgram(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z][A-Za-z0-9_.+-]*$"#, options: .regularExpression) != nil
    }

    /// `=cmd`(`=ls` 会被 zsh 展开成路径)或 `NAME=value`(排在最前面是变量赋值,真正的命令在后面)
    private static func isAssignment(_ word: String) -> Bool {
        if word.hasPrefix("=") { return true }
        guard let equals = word.firstIndex(of: "=") else { return false }
        let name = word[..<equals]
        return name.first.map { $0.isLetter || $0 == "_" } == true
            && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// 子命令:不带引号、不带路径与选项符号的词
    private static func isSubcommand(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z][A-Za-z0-9-]*$"#, options: .regularExpression) != nil
    }

    /// 被跑的那一个词(脚本的包、镜像、产品):不许带路径,不许是选项,也不许带 `@`——
    /// `go run 模块@版本` 会从网上下载并运行那个模块,不是本地东西
    private static func isTarget(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:-]*$"#, options: .regularExpression) != nil
    }

    /// 本身就去执行别的代码或程序的:给它们「始终允许」等于放开所有脚本与命令,一律不给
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

    private static func isRunner(_ word: String) -> Bool {
        let program = word.lowercased()
        return program.hasPrefix("python") || runners.contains(program)
    }

    /// 子命令有意义的多词命令:命令头 = 程序名 + 子命令。
    /// `uv`、`rustup` 不在里面:它们的 `run` 后面跟的是任意命令(`uv run python x.py`),按整条命令记
    static let families: Set<String> = [
        "git", "gh", "hub", "svn", "hg", "brew", "npm", "pnpm", "yarn",
        "cargo", "go", "pip", "pip3", "gem", "composer", "dotnet",
        "docker", "podman", "kubectl", "helm", "swift",
    ]

    /// 这一层子命令本身就是去执行别的代码的——命令头一旦免问,它后面的参数就没人看了,一律不给:
    /// - 解释器与再起别的程序的(`runners`):`docker exec`、`kubectl exec`、`pnpm node`、`brew ruby`;
    /// - 下载下来就跑的、调插件的(`downloadsAndRuns`):`npm x`、`pnpm dlx`、`npm explore`、`swift package plugin`;
    /// - 起服务、开监听的(`serves`):`git daemon`、`kubectl proxy`、`gem server`;
    /// - 包管理器里装包、拉更新、改配置的(`packageManagerVerbs`):装什么由参数定,装的东西当场跑安装脚本;
    ///   改了配置或清单(`npm config set script-shell`、`npm pkg set scripts.preinstall=…`),之后别的命令也照着跑;
    /// - 分组那一层里再起命令的(`docker compose run <服务> <命令>`),与各家族自己列的(`familyNever`)。
    private static func runsOtherCode(_ program: String, _ word: String, inGroup: Bool) -> Bool {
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

    /// 装包的:这些家族里 `packageManagerVerbs` 那些子命令不给
    private static let packageManagers: Set<String> = [
        "brew", "npm", "pnpm", "yarn", "cargo", "go", "pip", "pip3", "gem", "composer", "dotnet",
    ]

    /// 装包、拉更新、改配置的子命令(连字符后的也算:`create-project`);分组那一层里哪个家族都认。
    /// `pkg` 是改 package.json 的:改了生命周期脚本,下一次 install 就跑
    private static let packageManagerVerbs: Set<String> = [
        "install", "ci", "add", "i", "update", "upgrade", "init", "create", "config", "set", "require", "audit", "pkg",
    ]

    /// 这一层只是分组、后面还有一层子命令的(程序名 → 分组子命令):命令头带上第三层
    private static let groups: [String: String] = [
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
        "go": ["env"],
        // 这一层只是前缀,后面还能跟别的子命令:pnpm recursive 在所有子项目里并发跑一条命令,
        // yarn workspace <包> <命令>、yarn global 与 composer global <命令> 各在其作用域里再跑一条;update / upgrade 的别名
        "pnpm": ["up", "recursive", "multi"], "yarn": ["up", "workspace", "global"], "composer": ["global"],
        // pip wheel 当场构建远程地址上的包
        "pip": ["wheel"], "pip3": ["wheel"],
    ]

    /// 选项里已知能把只读子命令变成执行命令、写文件的(按「=」前的名字比;`-fprint` 系按前缀)。
    /// 多词命令的命令头不含选项,带这些选项的就不给命令头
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

    private static func isDangerousOption(_ word: String) -> Bool {
        guard word.hasPrefix("-") else { return false }
        let name = optionName(word)
        return dangerousOptions.contains(name) || name.hasPrefix("-fprint")
    }

    /// git 里丢弃未提交的改动、改写共享历史、删除引用的写法(ADR-0025 第 3 节;用户 2026-12-14 拍板:这些不给「始终允许」)。
    /// 这些事撤销不回来(reflog 里没有),清单里有了命令头也不该免问。只管 git——别的工具的删除命令
    /// (`kubectl delete`、`docker rm`)本来就是各自独立的命令头
    private static let gitDiscarding: Set<String> = [
        // 整个子命令都是:删未跟踪的文件;拿别的版本盖掉工作区;清掉不可达的对象(把 reflog 能找回的也清了)
        "clean", "restore", "prune",
    ]

    /// `git stash` 之后丢弃存档的两个
    private static let gitDiscardingNext: [String: Set<String>] = ["stash": ["drop", "clear"]]

    /// 选项:删除引用(`--delete`)、连工作区一起重置(`--hard`)、丢弃改动再切换(`--discard-changes`)、
    /// 整库镜像推送(`--mirror`);强推与强取另有 `--force…`(连字符后的也算:`--force-with-lease`)
    private static let gitDiscardingOptions: Set<String> = ["--delete", "--hard", "--discard-changes", "--mirror"]

    /// 短选项(连写里出现一个就算)。通用的:强推与强取 `-f`、删除引用 `-d` / `-D`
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
            if !letters.isDisjoint(with: gitDiscardingFlags) || !letters.isDisjoint(with: flags) { return true }
        }
        return false
    }

    /// `git checkout` 只有在建分支(带 `-b`,连写也算)时才有命令头,其余一律不给。分支名和文件名在词面上分不开
    /// (`git checkout Makefile` 既是合法的分支名,也会丢掉 Makefile 未提交的改动,本机实测),而头的粒度只到 `git checkout`:
    /// 对着切分支点过一次「始终允许」,取文件就也不问了。所以切分支、游离、回到上一个分支、取文件都照旧问——
    /// 要免问切分支,现成的替代是 `git switch`(它不接受路径)。`-B` 是强行重置已有的分支,不算建分支。
    /// 建分支时再跟 `--` 之后的路径、或 `--ours` / `--theirs`,仍然会覆盖工作区,也不给
    private static func discardsCheckout(_ rest: [String]) -> Bool {
        let createsBranch = rest.contains { word in (shortFlags(word) ?? []).contains("b") }
        if !createsBranch { return true }
        return rest.contains("--") || rest.contains(where: { $0 == "--ours" || $0 == "--theirs" })
    }

    /// 范围说明;命令太长只给开头
    private static func scope(_ kind: String, _ text: String) -> String {
        let shown = text.count > 80 ? String(text.prefix(80)) + "…" : text
        return "\(kind)「\(shown)」"
    }
}

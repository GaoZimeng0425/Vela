import Foundation

/// run_script 的命令头(ADR-0025 第 3 节):「始终允许」按命令头记,以后的命令对得上命令头才免问。
/// 两步:先把命令切成词、判它是不是「一条简单命令」,再取命令头。
///
/// 简单命令 = 一条命令,没有拼接与动态写法:只有词与空白,词里不带 shell 会再解释的东西——管道与串联
/// (`|` `&` `;` 换行)、重定向、各种展开(`$` 反引号 反斜杠 `*` `?` `[ ]` `{ }` `~` 命令替换)、括号、注释、
/// 排在最前面的变量赋值(`NAME=value cmd`)都不算;引号里只许字面内容(双引号里不许 `$` 与反斜杠)。
/// 不是简单命令的没有命令头:不套用清单,也不给「始终允许」——拆开、转写之后就是另一条命令,面板上看到的管不住它。
///
/// 命令头:
/// - 多词命令(`families`:git、brew、npm……):程序名 + 紧跟其后的子命令,子命令之后的参数与选项不进命令头
///   (跑脚本、子包的子命令再带上那一个词:`npm run build`、`swift package build`);
///   带已知能执行命令或写文件的选项(`dangerousOptions`)的没有命令头;
/// - 其余程序:整条命令(词与词之间压成一个空格)就是命令头——「允许一次 rm」不能变成「任何 rm 都不问」;
/// - 程序名带路径(`./x.sh`、`/bin/bash`)、选项排在子命令前面(`git -C dir status`)的没有命令头;
/// - `runners`(shell、解释器、再起别的程序的包装、脚本宿主)不给:它们本身就是去执行别的代码的。
enum ScriptHead {
    /// 切词:词与词之间只有空格、制表,引号里的空白不分词,引号本身留在词里(整条原样还原)。不是简单命令返回 nil
    static func words(in command: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var open = false  // 当前词已经开始(空引号 "" 也算一个词)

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
                } else if mark == "\"" && (character == "$" || character == "\\") {
                    return nil  // 双引号里 shell 还会再解释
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
                return nil  // 换行 = 另一条命令
            } else if isPlain(character) {
                current.append(character)
                open = true
            } else {
                return nil
            }
        }
        guard quote == nil else { return nil }  // 引号没闭合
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
        guard words.count >= 2, isSubcommand(words[1]) else { return nil }
        var head = [program, words[1]]
        if takesTarget(words[1]) {
            guard words.count >= 3, isTarget(words[2]) else { return nil }
            head.append(words[2])
        } else if program == "swift", words[1] == "package" {
            // package 的子命令各记各的:不带第三个词的 package 子命令会去运行插件
            guard words.count >= 3, isSubcommand(words[2]) else { return nil }
            head.append(words[2])
        }
        guard !words.dropFirst(head.count).contains(where: isDangerousOption) else { return nil }
        return AlwaysRule(key: prefix + head.joined(separator: " "), scope: scope("命令头", head.joined(separator: " ")))
    }

    private static let prefix = RuleTableGateKeeper.scriptRulePrefix

    /// 词里不经引号也照字面算的字符:文字与数字(含中文路径)、路径与选项里常见的几个符号(含连字符)。别的(含 `%` `!` `^` `#`)
    /// 一律当作 shell 会再解释:宁可少给,不可错给
    private static func isPlain(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "-._/,:@+=".contains(character)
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

    /// 被跑的那一个词(脚本的包、npm 的脚本名):不许带路径,不许是选项
    private static func isTarget(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:-]*$"#, options: .regularExpression) != nil
    }

    /// 子命令后面的那个词是「跑什么」
    private static func takesTarget(_ subcommand: String) -> Bool {
        ["run", "x", "exec", "dlx", "bx"].contains(subcommand)
    }

    /// 本身就去执行别的代码或程序的:给它们「始终允许」等于放开所有脚本与命令,一律不给
    static let runners: Set<String> = [
        // shell
        "bash", "sh", "zsh", "dash", "ksh", "mksh", "fish", "csh", "tcsh", "rc",
        // 解释器(python 按前缀认,python3、python3.12 都算)
        "perl", "ruby", "php", "lua", "luajit", "tclsh", "wish", "expect", "node", "nodejs", "deno", "bun",
        "julia", "rscript", "r", "gdb", "lldb", "awk", "gawk",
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

    /// 子命令有意义的多词命令:命令头 = 程序名 + 子命令
    static let families: Set<String> = [
        "git", "gh", "hub", "svn", "hg", "brew", "npm", "pnpm", "yarn",
        "cargo", "go", "rustup", "pip", "pip3", "uv", "gem", "composer", "dotnet",
        "docker", "podman", "kubectl", "helm", "swift",
    ]

    /// 选项里已知能把只读子命令变成执行命令、写文件的(按「=」前的名字比;`-fprint` 系按前缀)。
    /// 多词命令的命令头不含选项,带这些选项的就不给命令头
    static let dangerousOptions: Set<String> = [
        "--upload-pack", "--output", "--open-files-in-pager", "--ext-diff", "--textconv",
        "--exec", "--execdir", "-exec", "-execdir", "-delete", "-ok", "-okdir",
    ]

    private static func isDangerousOption(_ word: String) -> Bool {
        guard word.hasPrefix("-") else { return false }
        let name = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? word
        return dangerousOptions.contains(name) || name.hasPrefix("-fprint")
    }

    /// 范围说明;命令太长只给开头
    private static func scope(_ kind: String, _ text: String) -> String {
        let shown = text.count > 80 ? String(text.prefix(80)) + "…" : text
        return "\(kind)「\(shown)」"
    }
}

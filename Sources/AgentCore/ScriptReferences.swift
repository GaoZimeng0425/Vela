import Foundation

/// 一条命令会跑到的脚本文件:只认路径,不读文件(纯函数)
struct ScriptReference: Hashable {
    /// 依次试的绝对路径,第一个是普通文件的就是它
    let candidates: [String]
    /// 跑到它那一刻在哪些目录:它里面的相对路径从这里找起
    let directories: [String]
    /// 谁来跑(小写程序名);直接跑的是空串,看文件自己的 #!
    let runner: String
    /// 通配符对出来的实路径:文件名里自带 * ? 也不再展开,不然会一直对上自己
    var isLiteral = false

    /// 文件名那一段带通配符,要先对一遍目录
    var isPattern: Bool {
        !isLiteral && candidates.contains { (($0 as NSString).lastPathComponent).contains { "*?".contains($0) } }
    }
}

enum ScriptReferences {
    /// directories:相对路径从哪些目录找起;终端里打的不知道在哪,给空的。
    /// script:正文来自哪个脚本文件;里面的 $(dirname "$0") 换成它所在的目录,相对路径在别处找不到时也从那里找。
    /// expired:到点没有,一条命令问一次;到了就停,给的是半截,调用方要丢掉
    static func list(in command: String, home: String, directories: [String], script: String? = nil,
                     expired: () -> Bool = { false }) -> [ScriptReference] {
        var plain = RiskyCommand.withoutDescriptorRedirects(CommitMessages.strip(command)).replacingOccurrences(of: "&>", with: ">")
        plain = plain.replacingOccurrences(of: #"\$\(\s*pwd(?:\s+-[LP])?\s*\)|`\s*pwd\s*`|\$\{PWD\}|\$PWD\b"#,
                                           with: NSRegularExpression.escapedTemplate(for: "${\(workingKey)}"), options: .regularExpression)
        let own = script.map { ($0 as NSString).deletingLastPathComponent }
        if own != nil { plain = placing(in: plain) }
        var values = assignments(in: plain)
        if let own { values[ownKey] = [own] }
        plain = changingDirectory(spacingRedirects(plain))
        // 带空格的路径直接跑时会被按空格拆开:护住空格再认一遍,两遍的都要
        var found: [ScriptReference] = []
        var listed: Set<ScriptReference> = []
        // 有子 shell 括号的认不准跑到哪个目录了
        let grouped = plain.range(of: #"(^|[;&|\n{!'"]|\b(then|do|else|time)\b)\s*\((?!\()"#, options: .regularExpression) != nil
        let held = protectingSpaces(plain)
        for text in held == plain ? [plain] : [plain, held] {
            var walk = Walk(home: home, directories: directories + [own].compactMap(\.self), fallback: [own].compactMap(\.self), values: values,
                            unsure: grouped)
            for words in ExecutedCommands.list(text) {
                if expired() { return found }
                walk.read(words)
            }
            for reference in walk.found.map(restoringSpaces) where listed.insert(reference).inserted { found.append(reference) }
        }
        return found
    }

    private static let heldSpace = "\u{F8FF}"

    /// 引号里的路径与 `\ ` 里的空格换成占位
    private static func protectingSpaces(_ text: String) -> String {
        var result = ""
        var rest = text.startIndex
        for match in text.matches(of: #/(["'])([^"'\n;&|]*\/[^"'\n;&|]*)\1/#) where match.output.2.contains(" ") {
            result += text[rest..<match.range.lowerBound]
            result += "\"" + match.output.2.replacingOccurrences(of: " ", with: heldSpace) + "\""
            rest = match.range.upperBound
        }
        result += text[rest...]
        return result.replacingOccurrences(of: "\\ ", with: heldSpace)
    }

    private static func restoringSpaces(_ reference: ScriptReference) -> ScriptReference {
        let restore = { (path: String) in path.replacingOccurrences(of: heldSpace, with: " ") }
        return ScriptReference(candidates: reference.candidates.map(restore), directories: reference.directories.map(restore),
                               runner: reference.runner)
    }

    /// 引号外紧贴着的重定向分开:`bash x.sh>log`
    private static func spacingRedirects(_ command: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        var previous: Character = " "
        var beforePrevious: Character = " "
        for character in command {
            if escaped {
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let mark = quote {
                if character == mark { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if "<>".contains(character), !" \t\n<>&".contains(previous), !(previous.isNumber && beforePrevious.isWhitespace) {
                result.append(" ")
            }
            result.append(character)
            (beforePrevious, previous) = (previous, character)
        }
        return result
    }

    /// `env -C 目录 命令` 当成先 cd 过去
    private static func changingDirectory(_ command: String) -> String {
        command.replacingOccurrences(of: #"(?<![\w/.-])env\s+(?:-C\s*|--chdir[=\s]\s*)("[^"]*"|'[^']*'|[^\s;&|]+)\s+"#,
                                     with: "cd $1 && ", options: .regularExpression)
    }

    /// 脚本所在目录、当前目录在变量表里的名字
    private static let ownKey = "__vela_own"
    private static let workingKey = "__vela_pwd"

    /// 脚本取自己所在目录的几种常见写法,换成一个变量、由展开时填:直接换成路径的话,目录带空格、引号就切坏了
    private static func placing(in text: String) -> String {
        let own = NSRegularExpression.escapedTemplate(for: "${\(ownKey)}")
        return text
            .replacingOccurrences(of: #"\$\(\s*dirname\s+(--\s+)?"?\$(0|\{0\}|\{?BASH_SOURCE(\[0\])?(:-\$0)?\}?)"?\s*\)|\$\{(0|BASH_SOURCE(\[0\])?)%/\*\}|\$\{0:[aA]?:?h\}"#,
                                  with: own, options: .regularExpression)
            .replacingOccurrences(of: #"\$\(\s*cd\s+(?:-P\s+)?(?:--\s+)?"?((?:\$\{__vela_[a-z]+\}|[^"$()&;])+)"?\s*(?:>\s*/dev/null\s*)?&&\s*pwd(?:\s+-P)?\s*\)"#,
                                  with: "$1", options: .regularExpression)
    }

    /// 只赋过一次、值是字面的变量
    private static func assignments(in command: String) -> [String: [String]] {
        var values: [String: [String]] = [:]
        for match in command.matches(of: #/(?:^|[;&|\n(]|\bexport )[ \t]*([A-Za-z_][A-Za-z0-9_]*)=("[^"`(]*"|'[^']*'|[^\s;&|()"'`]*)(?=[\s;&|)]|$)/#) {
            values[String(match.output.1), default: []].append(CommandSegment.unquoted(match.output.2))
        }
        return values.filter { $0.value.count == 1 && $0.value[0].isEmpty == false }
    }

    private struct Walk {
        let home: String
        var directories: [String]
        let fallback: [String]
        var values: [String: [String]]
        /// 认不准眼下在哪个目录(子 shell、`cd -`、`popd`):几个候选里在的都要读
        var unsure: Bool
        /// 上一次 cd 之前在哪(`cd -`、`popd` 回得去)
        var earlier: [String] = []
        var written: Set<String> = []
        var found: [ScriptReference] = []
        var listed: Set<ScriptReference> = []

        mutating func read(_ words: [String]) {
            guard let first = words.first else { return }
            let program = CommandSegment.name(first)
            if ["cd", "pushd", "popd"].contains(program) {
                changeDirectory(program, words.dropFirst())
                return
            }
            if program == "for", words.count > 3, words[2] == "in" {
                // 取到归类与只问 git 的名额加一:再多的由个数上限报「太多」,不在这里悄悄丢
                values[words[1]] = Array(words.dropFirst(3).prefix(ScriptInspector.matchLimit))
                return
            }
            for target in targets(words, program) {
                // for 循环的每个值各是一个文件;一个值在几个目录里找的是同一个文件
                for path in expand(target).map(resolve) where !path.isEmpty && !written.contains(path[0]) {
                    for reference in references(path, runner: runner(program)) where listed.insert(reference).inserted {
                        found.append(reference)
                    }
                }
            }
            for (index, word) in words.enumerated() {
                // 盖着写的,内容就在这条命令里,磁盘上那份是旧的;>> 是接着写,旧的那半照样会跑
                if word.hasPrefix(">"), !word.hasPrefix(">>") {
                    let path = word == ">" ? words.dropFirst(index + 1).first ?? "" : String(word.dropFirst())
                    written.formUnion(expand(path).compactMap { resolve($0).first })
                }
            }
        }

        /// 通常一组候选只读第一个在的。认不准目录时拆成每个一条,各自从它所在的目录往下找
        private func references(_ paths: [String], runner: String) -> [ScriptReference] {
            guard unsure, paths.count > 1 else { return [ScriptReference(candidates: paths, directories: directories, runner: runner)] }
            // 不止一个候选的是相对路径,与 directories 一一对应
            return zip(paths, directories).map { path, directory in
                ScriptReference(candidates: [path], directories: [directory] + directories.filter { $0 != directory }, runner: runner)
            }
        }

        /// 切条之后认不出子 shell,也不一定认得对回到哪:之前的目录都留在后面当候选,第一个是眼下的
        private mutating func changeDirectory(_ program: String, _ arguments: ArraySlice<String>) {
            if program == "popd" || arguments.first == "-" {
                unsure = true
                directories = Self.unique(earlier + directories)
                return
            }
            let target = arguments.first { !$0.hasPrefix("-") } ?? "~"
            let targets = expand(target).filter { !$0.contains { "*?".contains($0) } }.map(resolve)
            // 循环里的 `cd $d`:不知道眼下是哪一个
            if targets.count > 1 { unsure = true }
            // 每个目标在眼下目录里的那个排前面,候选上限才不会被第一个目标占满
            // 系统认不了的长路径不留:一串相对的 cd 会越接越长,后面每一步都更慢
            let reached = (targets.compactMap(\.first) + targets.flatMap { $0.dropFirst() }).filter { $0.utf8.count <= Int(PATH_MAX) }
            earlier = directories
            directories = reached.isEmpty ? fallback : Self.unique(reached + directories)
        }

        private static func unique(_ paths: [String]) -> [String] {
            var seen: Set<String> = []
            return Array(paths.filter { seen.insert($0).inserted }.prefix(8))
        }

        /// 展开 ~、$HOME 与认得的变量;展不开的给空的
        private func expand(_ word: String) -> [String] {
            var results = [word]
            if word == "~" || word.hasPrefix("~/") { results = [home + word.dropFirst()] }
            for _ in 0..<4 {
                if let current = directories.first {
                    results = results.map { $0.replacingOccurrences(of: "${\(workingKey)}", with: current) }
                }
                if let match = results.first?.firstMatch(of: #/\$\{(\w+):?[-=]([^{}]*)\}/#) {
                    let name = String(match.output.1), whole = String(match.output.0), fallbackValue = String(match.output.2)
                    // 变量表里自己引用自己的(`D=${D:-x}`)用默认值
                    let own = values[name]?.filter { !$0.contains("$\(name)") && !$0.contains("${\(name)") } ?? []
                    results = results.flatMap { result in (own.isEmpty ? [fallbackValue] : own).map { result.replacingOccurrences(of: whole, with: $0) } }
                    continue
                }
                guard let match = results.first?.firstMatch(of: #/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/#) else { break }
                let key = String(match.output.1)
                guard let choices = key == "HOME" ? [home] : values[key] else { return [] }
                let name = String(match.output.0)
                // 几个循环变量乘起来会很多,同样到名额为止
                results = Array(results.lazy.flatMap { result in choices.map { value in
                    result.replacingOccurrences(of: name, with: value.hasPrefix("~/") ? home + value.dropFirst() : value)
                } }.prefix(ScriptInspector.matchLimit))
            }
            // 通配符只留文件名那一段的,读取端去对
            return results.filter { !$0.contains { "$`".contains($0) } && !($0 as NSString).deletingLastPathComponent.contains { "*?".contains($0) } }
        }

        private func resolve(_ path: String) -> [String] {
            guard !path.isEmpty else { return [] }
            if path.hasPrefix("/") { return [(path as NSString).standardizingPath] }
            return directories.map { ($0 as NSString).appendingPathComponent(path) }.map { ($0 as NSString).standardizingPath }
        }
    }

    private static let extraRunners: Set<String> = ["php", "lua", "luajit", "tclsh", "rscript", "julia", "expect", "tsx", "ts-node", "swift"]
    private static let extensions: Set<String> = [
        "sh", "bash", "zsh", "py", "rb", "js", "mjs", "cjs", "ts", "pl", "command", "php", "lua", "swift",
    ]

    private static func runner(_ program: String) -> String {
        CommandSegment.shells.contains(program) || CommandSegment.isInterpreter(program) || extraRunners.contains(program) ? program
            : ["source", "."].contains(program) ? "sh" : ""
    }

    /// 一个选项怎么处理后面的词
    private enum Option {
        /// 代码就在命令里、跑模块或读标准输入:后面的词都是参数
        case inline
        /// 只查语法,不跑
        case checking
        /// 后面单独跟一个值
        case valued
        /// 后面的值自己就是要跑的代码文件
        case loading
        /// 不带值,或拿不准:接着看
        case flag
    }

    /// 解释器(shell、python 之外)的选项。拿不准带不带值的不列:多读一个不存在的文件没有代价,漏掉脚本有
    private struct Options {
        var inline: Set<String> = []
        var valued: Set<String> = []
        var loading: Set<String> = []
        var checking: Set<String> = []

        func kind(_ word: String) -> Option {
            checking.contains(word) ? .checking : inline.contains(word) ? .inline : loading.contains(word) ? .loading : valued.contains(word) ? .valued : .flag
        }
    }

    private static let javascript = Options(
        inline: ["-e", "-p", "--eval", "--print"], valued: ["-C", "--conditions", "--env-file", "--loader", "--config", "--cwd", "--project"],
        loading: ["-r", "--require", "--import"])
    private static let node = Options(inline: javascript.inline, valued: javascript.valued, loading: javascript.loading,
                                      checking: ["-c", "--check"])
    private static let interpreters: [String: Options] = [
        "node": node, "bun": javascript, "deno": javascript, "tsx": javascript, "ts-node": javascript,
        "ruby": Options(inline: ["-e"], valued: ["-I", "-C", "-E"], loading: ["-r"], checking: ["-c"]),
        "perl": Options(inline: ["-e", "-E"], valued: ["-I"], checking: ["-c"]),
        "php": Options(inline: ["-r"], valued: ["-d", "-c"], checking: ["-l"]),
        "lua": Options(valued: ["-e"], loading: ["-l"]), "luajit": Options(valued: ["-e"], loading: ["-l"]),
        "swift": Options(inline: ["-e"]), "julia": Options(inline: ["-e"]), "rscript": Options(inline: ["-e"]),
        "expect": Options(inline: ["-c"]),
    ]

    private static func option(_ word: String, of program: String) -> Option {
        if word == "-" { return .inline }
        if CommandSegment.shells.contains(program) { return shellOption(word) }
        if program.hasPrefix("python") { return pythonOption(word) }
        let kind = interpreters[program]?.kind(word) ?? .flag
        if case .flag = kind, hasInlineLetter(word, program) { return .inline }
        return kind
    }

    /// perl、ruby 连写里带 e 的(`-ne`、`-pe`)代码在命令里;碰到自带值的字母,后面都是它的值
    private static func hasInlineLetter(_ word: String, _ program: String) -> Bool {
        guard ["perl", "ruby"].contains(program), word.hasPrefix("-"), !word.hasPrefix("--") else { return false }
        let perl = program == "perl"
        for letter in word.dropFirst() {
            if letter == "e" || perl && letter == "E" { return true }
            if (perl ? "IMmFixCdD" : "IrCEFixKW").contains(letter) { return false }
        }
        return false
    }

    /// shell:带 c 的(`-c`、`-lc`)是内联,`-s` 读标准输入,以 o / O 结尾的(`-euo`、`+O`)带一个值
    private static func shellOption(_ word: String) -> Option {
        if ["--rcfile", "--init-file"].contains(word) { return .loading }
        guard !word.hasPrefix("--") else { return .flag }
        let letters = word.dropFirst()
        if word.hasPrefix("-"), letters.contains("c") || letters.contains("s") { return .inline }
        if word.hasPrefix("-"), letters.contains("n") { return .checking }
        return letters.last == "o" || letters.last == "O" ? .valued : .flag
    }

    /// python:只有 -W -X 带值(连写在后面的不另取);连写里有 c、m 的后面是代码或模块
    private static func pythonOption(_ word: String) -> Option {
        if word == "--check-hash-based-pycs" { return .valued }
        guard word.hasPrefix("-"), !word.hasPrefix("--") else { return .flag }
        let letters = word.dropFirst()
        for index in letters.indices {
            switch letters[index] {
            case "c", "m": return .inline
            case "W", "X": return letters.index(after: index) == letters.endIndex ? .valued : .flag
            default: continue
            }
        }
        return .flag
    }

    /// `conda run -n 名字 命令`:跳过 run 自己的选项
    private static func afterRunOptions(_ words: ArraySlice<String>) -> [String] {
        var rest = words
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst(["-n", "--name", "-p", "--prefix", "--cwd"].contains(word) ? 2 : 1)
        }
        return Array(rest)
    }

    /// 这条命令要跑的文件(原样的词)
    private static func targets(_ all: [String], _ program: String) -> [String] {
        var words = all
        if ["npx", "bunx", "pnpx"].contains(program) { words = Array(all.dropFirst().drop { $0.hasPrefix("-") }) }
        if ["poetry", "pipenv", "conda"].contains(program), all.dropFirst().first == "run" { words = afterRunOptions(all.dropFirst(2)) }
        guard let first = words.first else { return [] }
        let program = CommandSegment.name(first)
        guard !runner(program).isEmpty else {
            // 直接跑的通配符只认 ./ 开头的:case 分支、数组里单独一行的 `*.sh` 切开后也长这样
            if first.contains(where: { "*?[".contains($0) }), !first.hasPrefix("./") { return [] }
            let ext = (first as NSString).pathExtension.lowercased()
            return (first.contains("/") && !first.contains("://") && !first.contains(" ")) || extensions.contains(ext) ? [first] : []
        }
        var files: [String] = []
        var rest = words.dropFirst()
        var afterOption = false
        while let word = rest.first {
            rest = rest.dropFirst()
            if word == "<" {
                if let input = rest.first { files.append(input) }
                rest = rest.dropFirst()
            } else if word.hasPrefix("<"), !word.hasPrefix("<<"), !word.hasPrefix("<(") {
                files.append(String(word.dropFirst()))
            } else if word.hasPrefix(">") || word.hasPrefix("<<") {
                if word == ">" || word == ">>" || word == "<<" || word == "<<<" { rest = rest.dropFirst() }
            } else if word.count > 1 && (word.hasPrefix("-") || word.hasPrefix("+")) || word == "-" {
                afterOption = true
                switch option(word, of: program) {
                case .checking: return files
                // 剩下的只可能还有 "< 文件"
                case .inline: rest = rest.drop { $0 != "<" }
                case .valued:
                    rest = rest.dropFirst()
                    afterOption = false
                case .loading:
                    if let value = rest.first { files.append(value) }
                    rest = rest.dropFirst()
                    afterOption = false
                case .flag: break
                }
            } else if ["bun", "deno"].contains(program), word == "run" {
                continue
            } else {
                // 第一个位置参数就是脚本,后面的是给它的参数。这几个还有不跑文件的子命令(swift build、bun install)
                let named = extensions.contains((word as NSString).pathExtension.lowercased())
                if ["swift", "bun", "deno"].contains(program), !named { return files }
                files.append(word)
                // 紧跟在认不出的选项后面、又不像文件的,可能是那个选项的值:记下,接着找
                if !afterOption || named || word.contains("/") { return files }
                afterOption = false
            }
        }
        return files
    }
}

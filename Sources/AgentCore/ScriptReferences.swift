import Foundation

/// 一条命令会跑到的脚本文件:只认路径,不读文件(纯函数)
struct ScriptReference: Equatable {
    /// 依次试的绝对路径,第一个是普通文件的就是它
    let candidates: [String]
    /// 跑到它那一刻在哪些目录:它里面的相对路径从这里找起
    let directories: [String]
    /// 谁来跑(小写程序名);直接跑的是空串,看文件自己的 #!
    let runner: String
}

enum ScriptReferences {
    /// directories:相对路径从哪些目录找起;终端里打的不知道在哪,给空的。
    /// script:正文来自哪个脚本文件;里面的 $(dirname "$0") 换成它所在的目录,相对路径在别处找不到时也从那里找
    static func list(in command: String, home: String, directories: [String], script: String? = nil) -> [ScriptReference] {
        var plain = RiskyCommand.withoutDescriptorRedirects(CommitMessages.strip(command)).replacingOccurrences(of: "&>", with: ">")
        plain = plain.replacingOccurrences(of: #"\$\(\s*pwd(?:\s+-[LP])?\s*\)|`\s*pwd\s*`|\$\{PWD\}|\$PWD\b"#,
                                           with: NSRegularExpression.escapedTemplate(for: "${\(workingKey)}"), options: .regularExpression)
        let own = script.map { ($0 as NSString).deletingLastPathComponent }
        if own != nil { plain = placing(in: plain) }
        var values = assignments(in: plain)
        if let own { values[ownKey] = [own] }
        var walk = Walk(home: home, directories: directories + [own].compactMap(\.self), fallback: [own].compactMap(\.self), values: values)
        for words in ExecutedCommands.list(plain) { walk.read(words) }
        return walk.found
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
        var written: Set<String> = []
        var found: [ScriptReference] = []

        mutating func read(_ words: [String]) {
            guard let first = words.first else { return }
            let program = CommandSegment.name(first)
            if program == "cd" || program == "pushd" {
                let target = words.dropFirst().first { !$0.hasPrefix("-") } ?? "~"
                let reached = expand(target).flatMap(resolve)
                directories = reached.isEmpty ? fallback : reached
                return
            }
            if program == "for", words.count > 3, words[2] == "in" {
                values[words[1]] = Array(words.dropFirst(3).prefix(8))
                return
            }
            for target in targets(words, program) {
                // for 循环的每个值各是一个文件;一个值在几个目录里找的是同一个文件
                for path in expand(target).map(resolve) where !path.isEmpty && !path.contains(where: written.contains) {
                    let reference = ScriptReference(candidates: path, directories: directories, runner: runner(program))
                    if !found.contains(reference) { found.append(reference) }
                }
            }
            for (index, word) in words.enumerated() {
                // 盖着写的,内容就在这条命令里,磁盘上那份是旧的;>> 是接着写,旧的那半照样会跑
                if word.hasPrefix(">"), !word.hasPrefix(">>") {
                    let path = word == ">" ? words.dropFirst(index + 1).first ?? "" : String(word.dropFirst())
                    written.formUnion(expand(path).flatMap(resolve))
                }
            }
        }

        /// 展开 ~、$HOME 与认得的变量;展不开的给空的
        private func expand(_ word: String) -> [String] {
            var results = [word]
            if word == "~" || word.hasPrefix("~/") { results = [home + word.dropFirst()] }
            for _ in 0..<4 {
                if let current = directories.first {
                    results = results.map { $0.replacingOccurrences(of: "${\(workingKey)}", with: current) }
                }
                guard let match = results.first?.firstMatch(of: #/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/#) else { break }
                let key = String(match.output.1)
                guard let choices = key == "HOME" ? [home] : values[key] else { return [] }
                let name = String(match.output.0)
                results = results.flatMap { result in choices.map { value in
                    result.replacingOccurrences(of: name, with: value.hasPrefix("~/") ? home + value.dropFirst() : value)
                } }
            }
            return results.filter { !$0.contains { "$`*?".contains($0) } }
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

        func kind(_ word: String) -> Option {
            inline.contains(word) ? .inline : loading.contains(word) ? .loading : valued.contains(word) ? .valued : .flag
        }
    }

    private static let javascript = Options(
        inline: ["-e", "-p", "--eval", "--print"], valued: ["-C", "--conditions", "--env-file", "--loader", "--config", "--cwd", "--project"],
        loading: ["-r", "--require", "--import"])
    private static let interpreters: [String: Options] = [
        "node": javascript, "bun": javascript, "deno": javascript, "tsx": javascript, "ts-node": javascript,
        "ruby": Options(inline: ["-e"], valued: ["-I", "-C", "-E"], loading: ["-r"]),
        "perl": Options(inline: ["-e", "-E"], valued: ["-I"]),
        "php": Options(inline: ["-r"], valued: ["-d", "-c"]),
        "lua": Options(valued: ["-e"], loading: ["-l"]), "luajit": Options(valued: ["-e"], loading: ["-l"]),
        "swift": Options(inline: ["-e"]), "julia": Options(inline: ["-e"]), "rscript": Options(inline: ["-e"]),
        "expect": Options(inline: ["-c"]),
    ]

    private static func option(_ word: String, of program: String) -> Option {
        if word == "-" { return .inline }
        if CommandSegment.shells.contains(program) { return shellOption(word) }
        if program.hasPrefix("python") { return pythonOption(word) }
        return interpreters[program]?.kind(word) ?? .flag
    }

    /// shell:带 c 的(`-c`、`-lc`)是内联,`-s` 读标准输入,以 o / O 结尾的(`-euo`、`+O`)带一个值
    private static func shellOption(_ word: String) -> Option {
        if ["--rcfile", "--init-file"].contains(word) { return .loading }
        guard !word.hasPrefix("--") else { return .flag }
        let letters = word.dropFirst()
        if word.hasPrefix("-"), letters.contains("c") || letters.contains("s") { return .inline }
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

    /// 这条命令要跑的文件(原样的词)
    private static func targets(_ all: [String], _ program: String) -> [String] {
        var words = all
        if ["npx", "bunx", "pnpx"].contains(program) { words = Array(all.dropFirst().drop { $0.hasPrefix("-") }) }
        guard let first = words.first else { return [] }
        let program = CommandSegment.name(first)
        guard !runner(program).isEmpty else {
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

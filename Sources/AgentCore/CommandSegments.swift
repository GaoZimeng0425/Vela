import Foundation

/// 命令切出来的一段。只用来归类(RiskyCommand),不是完整的 shell 解析
struct CommandSegment {
    /// 去掉引号、反斜杠、开头 `=` 之后的词
    let words: [String]
    /// 前面接的是管道
    let piped: Bool
    /// 段里有 `<<<`
    let hereString: Bool
    /// 段里接着 `<(…)`
    let processInput: Bool
    /// 段里接着 `$(…)` 或反引号
    let substitution: Bool
    /// 程序名的位置上就是一个命令替换
    let substitutedProgram: Bool

    /// 去掉变量赋值、关键字与包装命令(sudo、env、`sh -c`……)之后剩下的:第一个是程序
    var command: [String] { Self.unwrap(words) }
    /// 程序名:取文件名部分、转小写
    var program: String { command.first.map(Self.name) ?? "" }
    var arguments: [String] { Array(command.dropFirst()) }

    static func name(_ word: String) -> String {
        (word.split(separator: "/").last.map(String.init) ?? word).lowercased()
    }

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "mksh", "fish", "csh", "tcsh"]
    private static let keywords: Set<String> = ["{", "}", "{}", "!", "then", "do", "else", "elif", "if", "while", "until"]
    /// 包装命令 → 后面单独跟一个值的选项
    private static let wrappers: [String: Set<String>] = [
        "sudo": ["-u", "-g", "-h", "-p", "-C", "-U"], "doas": ["-u", "-C"], "env": ["-u", "-C", "-P", "-S"],
        "xargs": ["-I", "-n", "-L", "-P", "-s", "-E", "-d", "-a", "-R", "-J"], "nice": ["-n"],
        "timeout": ["-s", "-k"], "gtimeout": ["-s", "-k"], "stdbuf": ["-i", "-o", "-e"], "arch": ["-e", "-d"],
        "caffeinate": ["-t", "-w"], "uv": ["--with", "--python", "-p"], "nohup": [], "time": [], "exec": [],
        "command": [], "builtin": [], "noglob": [],
    ]

    /// python、python3、python3.12 都算
    static func isInterpreter(_ program: String) -> Bool {
        ["node", "deno", "bun", "ruby", "perl"].contains(program)
            || program.range(of: #"^python(\d+(\.\d+)?)?$"#, options: .regularExpression) != nil
    }

    /// `xargs` 的几种写法:带引号、反斜杠、完整路径
    static func isXargs(_ word: String) -> Bool {
        name(unquoted(Substring(word))) == "xargs"
    }

    static func isAssignment(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil
    }

    private static func unwrap(_ words: [String]) -> [String] {
        var rest = words[...]
        var wrapper: String?
        while let word = rest.first {
            let program = name(word)
            if keywords.contains(word) || isAssignment(word) {
                rest = rest.dropFirst()
            } else if let wrapper, word.hasPrefix("-") || isDuration(word) {
                rest = rest.dropFirst(wrappers[wrapper]?.contains(word) == true ? 2 : 1)
            } else if program == "command", rest.dropFirst().first?.lowercased() == "-v" {
                break // `command -v x` 只是查 x 在哪
            } else if program == "uv", rest.dropFirst().first == "run" {
                wrapper = program
                rest = rest.dropFirst(2)
            } else if program != "uv", wrappers[program] != nil, rest.count > 1 {
                wrapper = program
                rest = rest.dropFirst()
            } else if shells.contains(program), let inline = inlineStart(rest) {
                wrapper = nil
                rest = rest[inline...]
            } else {
                break
            }
        }
        return Array(rest)
    }

    /// `timeout`、`nice`、`xargs` 后面的数:`5`、`1.5m`
    private static func isDuration(_ word: String) -> Bool {
        word.range(of: #"^\d+(\.\d+)?[smhd]?$"#, options: .regularExpression) != nil
    }

    /// `sh -c 命令`、`zsh -lc 命令`:命令从哪个词开始
    private static func inlineStart(_ words: ArraySlice<String>) -> Int? {
        for index in words.indices.dropFirst() {
            let word = words[index]
            guard word.hasPrefix("-") else { return nil }
            if isShortFlag(word, containing: "c") { return index + 1 < words.endIndex ? index + 1 : nil }
        }
        return nil
    }

    static func isShortFlag(_ word: String, containing letter: Character) -> Bool {
        word.hasPrefix("-") && !word.hasPrefix("--") && word.dropFirst().contains(letter)
    }
}

/// 命令切段(纯函数)。两种切法,归类时取并集:`split` 引号里也切,宁可多问;
/// `quoted` 尊重引号与转义,引号里的分隔符不会把后面的参数切走
enum CommandSegments {
    /// nil = 有引号没合上
    static func quoted(_ command: String) -> [CommandSegment]? {
        let joined = command.replacingOccurrences(of: "\\\n", with: "")
        let commands = ShellWords.commands(in: joined)
        guard commands.closed else { return nil }
        return commands.list.compactMap { segment(of: $0.words.map { joined[$0] }, piped: $0.piped) }
    }

    private static func segment(of raw: [Substring], piped: Bool) -> CommandSegment? {
        let words = raw.flatMap { word -> [String] in
            // 带引号的整个算一个词;不带的照旧在 `<` `>` 处分开
            guard word.contains("\"") || word.contains("'") else { return CommandSegment.words(of: String(word)) }
            return [CommandSegment.unquoted(word)].filter { !$0.isEmpty }
        }
        guard !words.isEmpty else { return nil }
        let substitutes = raw.contains { !$0.hasPrefix("'") && ($0.contains("$(") || $0.contains("`")) }
        return CommandSegment(
            words: words, piped: piped, hereString: raw.contains { $0.contains("<<<") },
            processInput: false, substitution: substitutes, substitutedProgram: false
        )
    }

    /// 续行接上,按 `;` `&` `|`、换行、括号、`$(`、反引号切段
    static func split(_ command: String) -> [CommandSegment] {
        var splitter = Splitter()
        let joined = command.replacingOccurrences(of: "\\\n", with: "")
        var index = joined.startIndex
        while index < joined.endIndex {
            let character = joined[index]
            let next = joined.index(after: index)
            if character == "$", next < joined.endIndex, joined[next] == "(" {
                splitter.substitute()
                index = joined.index(after: next)
                continue
            }
            splitter.read(character)
            index = next
        }
        splitter.close()
        return splitter.segments
    }

    private struct Splitter {
        var segments: [CommandSegment] = []
        private var text = ""
        private var piped = false
        private var previous: Character = " "
        private var inBackticks = false
        private var processInput = false
        private var substitution = false
        private var substitutedProgram = false

        mutating func read(_ character: Character) {
            defer { previous = character }
            switch character {
            case "`":
                if !inBackticks { substitute() } else { close() }
                inBackticks.toggle()
            case "|":
                close()
                piped = previous != "|" // `||` 不是管道
            case "&":
                let afterPipe = previous == "|"
                close()
                if !afterPipe { piped = false }
            case ";", "\n", ")":
                close()
                if character != "\n" { piped = false }
            case "(":
                if text.hasSuffix("<") { processInput = true }
                close()
            default:
                text.append(character)
            }
        }

        /// 遇到命令替换:记在前面那一段上;它排在程序名的位置上就记给里面那一段
        mutating func substitute() {
            let head = String(text.reversed().drop { $0 == "\"" || $0 == "'" }.reversed())
            let atProgram = (head.isEmpty || head.last?.isWhitespace == true)
                && CommandSegment.words(of: head).allSatisfy(CommandSegment.isAssignment)
            substitution = true
            close()
            substitutedProgram = atProgram
            previous = "("
        }

        mutating func close() {
            let words = CommandSegment.words(of: text)
            if !words.isEmpty || substitutedProgram {
                segments.append(CommandSegment(
                    words: words, piped: piped, hereString: text.contains("<<<"),
                    processInput: processInput, substitution: substitution, substitutedProgram: substitutedProgram
                ))
                piped = false
                substitutedProgram = false
            }
            text = ""
            processInput = false
            substitution = false
        }
    }
}

extension CommandSegment {
    /// 切词:去引号、反斜杠、开头的 `=`
    static func words(of text: String) -> [String] {
        text.split { $0.isWhitespace || $0 == "<" || $0 == ">" }
            .map(unquoted)
            .filter { !$0.isEmpty }
    }

    static func unquoted(_ word: Substring) -> String {
        String(word.filter { !"\"'\\".contains($0) }.drop { $0 == "=" })
    }
}

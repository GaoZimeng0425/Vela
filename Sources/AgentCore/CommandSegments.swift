import Foundation

/// 命令切出来的一段。只用来归类(RiskyCommand),不是完整的 shell 解析:引号里也照样切,宁可多问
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
    private static let wrappers: Set<String> = [
        "sudo", "doas", "env", "nohup", "time", "nice", "exec", "command", "builtin", "caffeinate", "timeout", "stdbuf", "xargs",
    ]

    static func isAssignment(_ word: String) -> Bool {
        word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil
    }

    private static func unwrap(_ words: [String]) -> [String] {
        var rest = words[...]
        var wrapped = false
        while let word = rest.first {
            let program = name(word)
            if keywords.contains(word) || isAssignment(word) {
                rest = rest.dropFirst()
            } else if wrapped, word.hasPrefix("-") || word.allSatisfy(\.isNumber) {
                rest = rest.dropFirst()
            } else if program == "command", rest.dropFirst().first?.lowercased() == "-v" {
                break // `command -v x` 只是查 x 在哪
            } else if wrappers.contains(program), rest.count > 1 {
                wrapped = true
                rest = rest.dropFirst()
            } else if shells.contains(program), let inline = inlineStart(rest) {
                wrapped = false
                rest = rest[inline...]
            } else {
                break
            }
        }
        return Array(rest)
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

/// 命令切段(纯函数)
enum CommandSegments {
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
            .map { word in String(word.filter { !"\"'\\".contains($0) }.drop { $0 == "=" }) }
            .filter { !$0.isEmpty }
    }
}

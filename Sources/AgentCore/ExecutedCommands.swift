import Foundation

/// 命令里真会执行的那几条(前台规则用)。认引号:引号里的话不是命令;heredoc 正文只在喂给 shell、
/// 或没引定界符且带命令替换时才算;`sh -c` 的参数、引号里的 `$(…)` 与反引号再认一遍。
/// 归类(`RiskyCommand`)故意不认引号、宁可多问;这里认,因为多问一次前台、用户拒了就整场记住
enum ExecutedCommands {
    private static let maxDepth = 4

    /// 每条是去掉引号与包装命令后的词,第一个是程序
    static func list(_ command: String, depth: Int = 0) -> [[String]] {
        guard depth < maxDepth else { return [] }
        let (code, substitutions) = scan(command.replacingOccurrences(of: "\\\n", with: ""))
        var result: [[String]] = []
        for simple in ShellWords.commands(in: code).list {
            let words = simple.words.map { unquoted(code[$0]) }.filter { !$0.isEmpty }
            let segment = CommandSegment(words: words, piped: false, hereString: false, processInput: false,
                                         substitution: false, substitutedProgram: false).command
            guard let first = segment.first else { continue }
            // `sh -c '…'` 拆开包装后剩下整段脚本
            if first.contains(where: { " \t\n;&|".contains($0) }) {
                result += list(first, depth: depth + 1)
            } else {
                result.append(segment)
            }
        }
        return result + substitutions.flatMap { list($0, depth: depth + 1) }
    }

    private static func unquoted(_ word: Substring) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        for character in word {
            if escaped {
                result.append(character)
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let mark = quote {
                if character == mark { quote = nil } else { result.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// 摘掉 heredoc 正文,收下引号与正文里会被展开执行的那几段
    private static func scan(_ command: String) -> (code: String, substitutions: [String]) {
        var code: [String] = []
        var substitutions: [String] = []
        var quote: Character?
        var pending: [(end: String, literal: Bool, runs: Bool)] = []
        var body: [Substring] = []
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let heredoc = pending.first {
                if line.drop(while: { $0 == "\t" }) == heredoc.end {
                    if heredoc.runs { substitutions.append(body.joined(separator: "\n")) }
                    if !heredoc.literal { substitutions += expansions(in: body.joined(separator: "\n")) }
                    pending.removeFirst()
                    body = []
                } else {
                    body.append(line)
                }
                continue
            }
            code.append(String(line))
            let unquotedPart = outsideQuotes(line, &quote)
            // `<<<` 是就地字符串,不是 heredoc
            for match in unquotedPart.matches(of: #/<<<|<<-?\s*/#) where match.output != "<<<" {
                let rest = line.dropFirst(unquotedPart.distance(from: unquotedPart.startIndex, to: match.range.upperBound))
                let delimiter = rest.prefix { !" \t;&|<>()".contains($0) }
                guard !delimiter.isEmpty else { continue }
                pending.append((unquoted(delimiter), delimiter.contains { "'\"\\".contains($0) }, feedsShell(unquotedPart)))
            }
        }
        let text = code.joined(separator: "\n")
        return (text, substitutions + expansions(in: text, onlyQuoted: true))
    }

    /// 引号里的字换成占位,长度不变;引号状态跨行带着走
    private static func outsideQuotes(_ line: Substring, _ quote: inout Character?) -> String {
        var result = ""
        var escaped = false
        for character in line {
            if escaped {
                escaped = false
                result.append("_")
            } else if let mark = quote {
                if character == mark { quote = nil } else if character == "\\", mark == "\"" { escaped = true }
                result.append("_")
            } else {
                if character == "\"" || character == "'" { quote = character }
                if character == "\\" { escaped = true }
                result.append(character)
            }
        }
        return result
    }

    private static func feedsShell(_ line: String) -> Bool {
        line.split { " \t;&|()".contains($0) }.contains { CommandSegment.shells.contains(CommandSegment.name(String($0))) }
    }

    /// `$(…)` 与反引号里的内容。`onlyQuoted`:只取双引号里的(引号外的切条时已经切开)
    private static func expansions(in text: String, onlyQuoted: Bool = false) -> [String] {
        var found: [String] = []
        var quote: Character?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            var next = text.index(after: index)
            if character == "\\", quote != "'", next < text.endIndex {
                next = text.index(after: next)
            } else if onlyQuoted, quote == "'" {
                if character == "'" { quote = nil }
            } else if onlyQuoted, character == "\"" || (character == "'" && quote == nil) {
                quote = quote == nil ? character : nil
            } else if !onlyQuoted || quote != nil {
                if character == "$", next < text.endIndex, text[next] == "(" {
                    let start = text.index(after: next)
                    var open = 1
                    let end = text[start...].firstIndex { inner in
                        if inner == "(" { open += 1 } else if inner == ")" { open -= 1 }
                        return open == 0
                    } ?? text.endIndex
                    found.append(String(text[start..<end]))
                    next = end
                } else if character == "`" {
                    let end = text[next...].firstIndex(of: "`") ?? text.endIndex
                    found.append(String(text[next..<end]))
                    next = end < text.endIndex ? text.index(after: end) : end
                }
            }
            index = next
        }
        return found
    }
}

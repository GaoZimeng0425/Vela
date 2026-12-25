import Foundation

/// 归类之前摘掉说明文字:`git commit / tag / merge` 的 `-m`、`--message` 的值。
/// 里面写的是话,不是要执行的东西;有 `$(` 或反引号的 shell 会执行,不摘
enum CommitMessages {
    static func strip(_ command: String) -> String {
        var result = command
        for range in ShellWords.commands(in: command).list.flatMap({ messageRanges($0.words, in: command) }).reversed() {
            result.removeSubrange(range)
        }
        return result
    }

    private static func messageRanges(_ words: [Range<String.Index>], in command: String) -> [Range<String.Index>] {
        let plain = words.map { CommandSegment.words(of: String(command[$0])).joined(separator: " ") }
        guard let git = plain.firstIndex(where: { CommandSegment.name($0) == "git" }),
              plain[git...].contains(where: { ["commit", "tag", "merge"].contains($0) }) else { return [] }
        var ranges: [Range<String.Index>] = []
        var isValue = false
        for range in words[git...] {
            let word = command[range]
            if isValue {
                isValue = false
                if isLiteral(word) { ranges.append(range) }
            } else if word.range(of: #"^(-[A-Za-z]*m|--message)$"#, options: .regularExpression) != nil {
                isValue = true
            } else if let option = word.range(of: #"^(-[A-Za-z]*?m|--message=)"#, options: .regularExpression),
                      isLiteral(word[option.upperBound...]) {
                ranges.append(option.upperBound..<range.upperBound)
            }
        }
        return ranges
    }

    /// 整个值是一对单引号,或里面没有会执行的东西。`'a'"$(…)"` 开头是单引号,后面照样执行
    private static func isLiteral(_ value: Substring) -> Bool {
        let single = value.count > 1 && value.hasPrefix("'") && value.hasSuffix("'")
            && !value.dropFirst().dropLast().contains("'")
        return single || !(value.contains("$(") || value.contains("`"))
    }
}

/// 尊重引号与转义的切法:按引号外的分隔符分成一条条命令,每条是若干词在原文里的位置
enum ShellWords {
    struct Command {
        var words: [Range<String.Index>] = []
        /// 前面接的是管道
        var piped = false
    }

    /// `closed` 为 false:有引号没合上,切出来的不可信
    static func commands(in command: String) -> (list: [Command], closed: Bool) {
        var list = [Command()]
        var start: String.Index?
        var quote: Character?
        var escaped = false
        var comment = false
        var previous: Character = " "

        func closeWord(at end: String.Index) {
            if let from = start { list[list.count - 1].words.append(from..<end) }
            start = nil
        }

        for index in command.indices {
            let character = command[index]
            defer { previous = character }
            if comment, character != "\n" { continue }
            comment = false
            if escaped {
                escaped = false
            } else if let mark = quote {
                if character == mark { quote = nil } else if character == "\\", mark == "\"" { escaped = true }
            } else if ";&|()`\n".contains(character) {
                closeWord(at: index)
                // `||` 不是管道;`|` 之后的空命令(`|&`、`| (`)把管道传下去
                let carries = list[list.count - 1].words.isEmpty && list[list.count - 1].piped
                let piped = character == "|" ? previous != "|" : carries && character != ";"
                list.append(Command(piped: piped))
            } else if character == " " || character == "\t" {
                closeWord(at: index)
            } else if character == "#", start == nil {
                comment = true
            } else {
                if start == nil { start = index }
                if character == "\"" || character == "'" { quote = character }
                if character == "\\" { escaped = true }
            }
        }
        closeWord(at: command.endIndex)
        return (list, quote == nil)
    }
}

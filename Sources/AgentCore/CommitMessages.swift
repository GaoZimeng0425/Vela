import Foundation

/// 归类之前摘掉说明文字:`git commit / tag / merge` 的 `-m`、`--message` 的值。
/// 里面写的是话,不是要执行的东西;有 `$(` 或反引号的 shell 会执行,不摘
enum CommitMessages {
    static func strip(_ command: String) -> String {
        var result = command
        for range in simpleCommands(in: command).flatMap({ messageRanges($0, in: command) }).reversed() {
            result.removeSubrange(range)
        }
        return result
    }

    /// 按引号外的分隔符切成一条条命令,每条是若干词在原文里的位置
    private static func simpleCommands(in command: String) -> [[Range<String.Index>]] {
        var commands: [[Range<String.Index>]] = [[]]
        var start: String.Index?
        var quote: Character?
        var escaped = false

        func closeWord(at end: String.Index) {
            if let from = start { commands[commands.count - 1].append(from..<end) }
            start = nil
        }

        for index in command.indices {
            let character = command[index]
            if escaped {
                escaped = false
            } else if let mark = quote {
                if character == mark { quote = nil } else if character == "\\", mark == "\"" { escaped = true }
            } else if ";&|()`\n".contains(character) {
                closeWord(at: index)
                commands.append([])
            } else if character == " " || character == "\t" {
                closeWord(at: index)
            } else {
                if start == nil { start = index }
                if character == "\"" || character == "'" { quote = character }
                if character == "\\" { escaped = true }
            }
        }
        closeWord(at: command.endIndex)
        return commands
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

    private static func isLiteral(_ value: Substring) -> Bool {
        value.hasPrefix("'") || !(value.contains("$(") || value.contains("`"))
    }
}

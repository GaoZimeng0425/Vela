import Foundation

/// 归类之前摘掉写进 Markdown 的正文:`cat > x.md <<'界'` 里的是话,不是要执行的东西。
/// 只在整条命令除此之外都无害时摘——同一条里还能跑它、搬它、改它的,照原文认
enum DocumentBodies {
    static func strip(_ command: String) -> String {
        guard command.contains("<<"), !command.contains("\r") else { return command }
        let lines = command.components(separatedBy: "\n")
        var kept: [String] = []
        var heads: Set<Int> = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            kept.append(line)
            let after = lines[(index + 1)...]
            if let mark = delimiter(of: line), let end = after.firstIndex(of: mark), !deletes(lines[(index + 1)..<end]) {
                heads.insert(kept.count - 1)
                index = end + 1
            } else if isSelfContained(line) {
                index += 1
            } else {
                // 之后的行是不是正文已经说不准了
                kept += after
                break
            }
        }
        guard !heads.isEmpty, isHarmless(kept, heads: heads) else { return command }
        return kept.joined(separator: "\n")
    }

    private static let target = #"[^\s{}$`'"\\;&|<>()*?\[\]]+\.(md|markdown)"#
    private static let quotedMark = #"<<[ \t]*('[A-Za-z0-9_]+'|"[A-Za-z0-9_]+")"#

    /// 整行就是往 Markdown 文件里写一段引号界定的 heredoc:返回终止行
    private static func delimiter(of line: String) -> String? {
        let forms = [
            #"cat[ \t]*>>?[ \t]*"# + target + #"[ \t]*"# + quotedMark,
            #"cat[ \t]*"# + quotedMark + #"[ \t]*>[ \t]*"# + target,
        ]
        let isHead = forms.contains {
            line.range(of: #"^[ \t]*"# + $0 + #"[ \t]*\z"#, options: .regularExpression) != nil
        }
        guard isHead, let mark = line.range(of: quotedMark, options: .regularExpression) else { return nil }
        return String(line[mark].filter { !"<'\" \t".contains($0) })
    }

    /// 删除始终问:正文里写着删除的不摘
    private static func deletes(_ body: ArraySlice<String>) -> Bool {
        RiskyCommand.risks(in: body.joined(separator: "\n")).contains(.delete)
    }

    /// 这一行自己收得住:引号合上了,没有续行和别的 heredoc,下一行才认得出是新命令
    private static func isSelfContained(_ line: String) -> Bool {
        !line.contains("<<") && !line.contains("$'") && !line.hasSuffix("\\") && ShellWords.commands(in: line).closed
    }

    private static func isHarmless(_ lines: [String], heads: Set<Int>) -> Bool {
        let rest = lines.joined(separator: "\n")
        if rest.range(of: #"\$\(|`|<\(|>\(|\beval\b"#, options: .regularExpression) != nil { return false }
        let others = lines.indices.filter { !heads.contains($0) }.map { lines[$0] }.joined(separator: "\n")
        let harmlessRedirects = #"([0-9]*>&[0-9-]+|>[ \t]*/dev/null)(?![\w./-])"#
        guard !others.replacingOccurrences(of: harmlessRedirects, with: "", options: .regularExpression).contains(">"),
              let segments = CommandSegments.quoted(rest) else { return false }
        return segments.allSatisfy(RiskyCommand.isHarmless)
    }
}

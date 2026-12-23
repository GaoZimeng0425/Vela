import Foundation
import SecretVault

/// 把 shell 命令里的引用换成取环境变量的写法。shell 在哪种引号里展开变量不一样,所以要跟着引号走:
/// 单引号里不展开,得先收住单引号、用双引号取值、再接着开;没有引号的地方也套上双引号,值里有空格不会被拆开。
struct ShellSecretRewriter {
    /// 带引号的 heredoc(`<<'EOF'`)里 shell 一个字都不展开,换成变量名也没用
    struct QuotedHeredoc: Error, LocalizedError, Equatable {
        let ref: SecretRef

        var errorDescription: String? {
            "\(ref.text) 写在带引号的 heredoc 里,shell 不展开,换不了;命令没有执行。让脚本自己读环境变量 \(ShellSecretRewriter.variable(for: ref))"
        }
    }

    static func variable(for ref: SecretRef) -> String { "VELA_SECRET_\(ref.id)" }

    static func rewrite(_ command: String) throws -> String {
        var rewriter = ShellSecretRewriter(command)
        try rewriter.run()
        return rewriter.output
    }

    private enum Quoting {
        case none, double, single
        /// `$'…'`:也不展开变量,但反斜杠照转义
        case ansi
        /// `$(…)`、`(…)` 里面:引号从头算起
        case group
    }

    private struct Heredoc {
        let delimiter: String
        let quoted: Bool
        let stripsTabs: Bool
    }

    private let source: [Character]
    private var position = 0
    private var output = ""
    private var stack: [Quoting] = [.none]
    private var pending: [Heredoc] = []

    private init(_ command: String) {
        source = Array(command)
    }

    private var quoting: Quoting { stack.last ?? .none }

    private mutating func run() throws {
        while position < source.count {
            if let ref = takeRef() {
                output += expansion(of: ref)
                continue
            }
            try step()
        }
    }

    /// 认出一个引用就跳过它
    private mutating func takeRef() -> SecretRef? {
        guard source[position] == "⟦", let end = source[position...].firstIndex(of: "⟧") else { return nil }
        let text = String(source[position...end])
        guard let ref = SecretRef.all(in: text).first, ref.text.count <= text.count, text.hasPrefix(SecretRef.openingMark) else { return nil }
        position = end + 1
        return ref
    }

    private func expansion(of ref: SecretRef) -> String {
        let value = "${\(Self.variable(for: ref))}"
        return switch quoting {
        case .none, .group: "\"\(value)\""
        case .double: value
        case .single: "'\"\(value)\"'"
        case .ansi: "'\"\(value)\"$'"
        }
    }

    private mutating func step() throws {
        let character = source[position]
        switch quoting {
        case .single:
            if character == "'" { stack.removeLast() }
            copy(1)
        case .ansi:
            if character == "\\" { return copy(2) }
            if character == "'" { stack.removeLast() }
            copy(1)
        case .double:
            if character == "\\" { return copy(2) }
            if character == "\"" { stack.removeLast() }
            if follows("$(") { stack.append(.group); return copy(2) }
            copy(1)
        case .none, .group:
            try stepUnquoted(character)
        }
    }

    private mutating func stepUnquoted(_ character: Character) throws {
        switch character {
        case "\\": copy(2)
        case "'": stack.append(.single); copy(1)
        case "\"": stack.append(.double); copy(1)
        case "$" where follows("$'"): stack.append(.ansi); copy(2)
        case "(": stack.append(.group); copy(1)
        case ")":
            if quoting == .group { stack.removeLast() }
            copy(1)
        case "#" where startsWord: copyLine()  // 注释里的撇号不算引号
        case "<" where follows("<<<"): copy(3)
        case "<" where follows("<<"): openHeredoc()
        case "\n":
            copy(1)
            try copyHeredocs()
        default: copy(1)
        }
    }

    private var startsWord: Bool {
        position == 0 || source[position - 1].isWhitespace || ";&|(".contains(source[position - 1])
    }

    private func follows(_ text: String) -> Bool {
        source[position...].starts(with: text)
    }

    private mutating func copy(_ count: Int) {
        let end = min(position + count, source.count)
        output += String(source[position..<end])
        position = end
    }

    private mutating func copyLine() {
        while position < source.count, source[position] != "\n" { copy(1) }
    }

    /// `<<EOF`、`<<-EOF`、`<<'EOF'`、`<<"EOF"`、`<<\EOF`:正文从下一行开始
    private mutating func openHeredoc() {
        copy(2)
        let stripsTabs = position < source.count && source[position] == "-"
        if stripsTabs { copy(1) }
        while position < source.count, source[position] == " " || source[position] == "\t" { copy(1) }
        let start = position
        while position < source.count, !source[position].isWhitespace, !";&|<>()".contains(source[position]) { copy(1) }
        let word = String(source[start..<position])
        let delimiter = word.filter { !"'\"\\".contains($0) }
        guard !delimiter.isEmpty else { return }
        pending.append(Heredoc(delimiter: delimiter, quoted: delimiter != word, stripsTabs: stripsTabs))
    }

    private mutating func copyHeredocs() throws {
        for heredoc in pending {
            while position < source.count {
                let end = source[position...].firstIndex(of: "\n") ?? source.count
                let line = String(source[position..<end])
                let refs = SecretRef.all(in: line)
                if heredoc.quoted, let ref = refs.first { throw QuotedHeredoc(ref: ref) }
                output += SecretRef.replacing(in: line) { "${\(Self.variable(for: $0))}" }
                position = end
                if position < source.count { copy(1) }
                if (heredoc.stripsTabs ? String(line.drop { $0 == "\t" }) : line) == heredoc.delimiter { break }
            }
        }
        pending = []
    }
}

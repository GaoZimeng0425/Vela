import Foundation
import SecretVault

/// 把 shell 命令里的引用换成取环境变量的写法。shell 在哪种引号里展开变量不一样,所以要跟着引号走:
/// 单引号里不展开,得先收住单引号、用双引号取值、再接着开;没有引号的地方也套上双引号,值里有空格不会被拆开。
struct ShellSecretRewriter {
    /// 说不准引用那里 shell 展不展开的写法:带引号的 heredoc、反引号、算术、`case`、带引号的 `${…}`。
    /// 猜错了命令拿到的是变量名本身,还不报错,所以不执行,让模型换个写法
    struct Unsure: Error, LocalizedError, Equatable {
        let ref: SecretRef

        var errorDescription: String? {
            let variable = ShellSecretRewriter.variable(for: ref)
            return "这条命令的写法里换不了 \(ref.text),没有执行。把引用换成双引号里的 \"$\(variable)\",或让脚本自己读环境变量 \(variable)"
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
    /// 走到这里之前遇到过没有跟踪的写法:后面的引用在什么引号里说不准了
    private var unsure = false

    private init(_ command: String) {
        source = Array(command)
    }

    private var quoting: Quoting { stack.last ?? .none }

    private mutating func run() throws {
        while position < source.count {
            if let ref = takeRef() {
                guard !unsure else { throw Unsure(ref: ref) }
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
            if character == "\\" { return try copyEscaped() }
            if character == "'" { stack.removeLast() }
            copy(1)
        case .double:
            if character == "\\" { return try copyEscaped() }
            if character == "\"" { stack.removeLast() }
            if character == "`" || follows("$((") || follows("$[") { unsure = true }
            if follows("${") { return copyParameter() }
            if follows("$(") { stack.append(.group); return copy(2) }
            copy(1)
        case .none, .group:
            try stepUnquoted(character)
        }
    }

    private mutating func stepUnquoted(_ character: Character) throws {
        switch character {
        case "\\": try copyEscaped()
        case "`": unsure = true; copy(1)
        case "$" where follows("$["): unsure = true; copy(1)
        case "$" where follows("${"): copyParameter()
        case "(" where follows("(("): unsure = true; copy(1)
        case "(" where follows("(#"): unsure = true; copy(1)  // zsh 的匹配选项,不是注释
        case "c" where startsWord && quoting == .group && follows("case"): unsure = true; copy(1)  // 模式后面的 ) 不成对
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
        let end = source[position...].firstIndex(of: "\n") ?? source.count
        output += SecretRef.replacing(in: String(source[position..<end]), using: Self.variable(for:))
        position = end
    }

    /// 反斜杠连着后面一个字一起抄。后面是引用的不行:转义会落到换进去的引号或 $ 上
    private mutating func copyEscaped() throws {
        copy(1)
        guard position < source.count else { return }
        if let ref = takeRef() { throw Unsure(ref: ref) }
        copy(1)
    }

    /// `${名字}` 与简单的 `${名字:-默认}` 照抄;里面有引号、嵌套或引用的,引号怎么算各家 shell 不一样
    private mutating func copyParameter() {
        let end = source[position...].firstIndex(of: "}") ?? source.count - 1
        let content = source[(position + 2)..<max(end, position + 2)]
        guard content.contains(where: { "'\"`\\${⟦".contains($0) }) else { return copy(end - position + 1) }
        unsure = true
        copy(2)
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
        // 引号没成对:结束词里有空格,这里没读全
        if word.filter({ $0 == "'" }).count % 2 != 0 || word.filter({ $0 == "\"" }).count % 2 != 0 { unsure = true }
        guard !delimiter.isEmpty else { return }
        pending.append(Heredoc(delimiter: delimiter, quoted: delimiter != word, stripsTabs: stripsTabs))
    }

    private mutating func copyHeredocs() throws {
        for heredoc in pending {
            var nested = false
            while position < source.count {
                let end = source[position...].firstIndex(of: "\n") ?? source.count
                let line = String(source[position..<end])
                let refs = SecretRef.all(in: line)
                nested = nested || line.contains("$(") || line.contains("`") || line.contains("${") || line.contains("$[")
                if heredoc.quoted || nested || unsure || line.contains("\\⟦"), let ref = refs.first { throw Unsure(ref: ref) }
                output += SecretRef.replacing(in: line) { "${\(Self.variable(for: $0))}" }
                position = end
                if position < source.count { copy(1) }
                if (heredoc.stripsTabs ? String(line.drop { $0 == "\t" }) : line) == heredoc.delimiter { break }
            }
        }
        pending = []
    }
}

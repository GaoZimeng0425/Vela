import Foundation

/// 把 `for 名 in 字面…; do … done` 里 curl 参数中的 `$名` 换成列表里的真值,好按真值归类。
/// 只在换完那条 curl 只是查询时换;变量可能在别处被改过、值可能变出新参数的,整条不换
enum LoopValues {
    private static let limit = 64
    /// 每种组合都要把整条命令归类一遍,「组合数 × 命令字节数」超过这个数就不代入、照旧问,免得卡住审批。
    /// 依据:2026-12-28 那批误弹卡里最大的是 21 × 681 = 14301,留了近三倍
    private static let workLimit = 40000

    private struct Loop {
        /// for 那条命令的序号
        let id: Int
        let name: String
        let values: [String]
    }

    private struct Reference {
        let range: Range<String.Index>
        let loop: Loop
    }

    private struct Scan {
        var headers: [Int: String] = [:]
        /// 循环体里的 curl:第几条命令、外面套着哪些循环
        var queries: [(command: Int, loops: [Loop])] = []
    }

    /// 每种取值组合各一份命令;没什么可换的返回空
    static func expansions(of command: String) -> [String] {
        guard ["IFS", "<<", "$'", "\r"].allSatisfy({ !command.contains($0) }) else { return [] }
        let joined = command.replacingOccurrences(of: "\\\n", with: "")
        let parsed = ShellWords.commands(in: joined)
        guard parsed.closed else { return [] }
        let commands = parsed.list.map(\.words).filter { !$0.isEmpty }
        let words = commands.map { $0.map { String(joined[$0]) } }
        guard let scan = scan(words) else { return [] }
        let references = scan.queries.flatMap { query in
            substitutable(commands[query.command], query.loops, in: joined)
        }
        let names = Set(references.map(\.loop.name))
        // 同名的 for 出现两次(嵌套时里层改的是同一个变量),取哪个值说不准
        let repeated = names.contains { name in scan.headers.values.filter { $0 == name }.count > 1 }
        guard !references.isEmpty, !repeated, untouched(words, names: names, headers: Set(scan.headers.keys)),
              let choices = combinations(references.map(\.loop)),
              choices.count * joined.utf8.count <= workLimit else { return [] }
        return choices.map { replacing(references, with: $0, in: joined) }
    }

    // MARK: 认循环

    /// 按命令位置配对 do / done;配不上返回 nil
    private static func scan(_ commands: [[String]]) -> Scan? {
        var found = Scan()
        var stack: [Loop?] = []
        var pending: Loop?
        let keywords: Set<String> = ["do", "done", "then", "else", "elif", "{", "!", "if", "while", "until", "time"]
        for (index, words) in commands.enumerated() {
            var rest = words[...]
            while let word = rest.first, keywords.contains(word) {
                if word == "do" {
                    stack.append(pending)
                    pending = nil
                } else if word == "done" {
                    guard stack.popLast() != nil else { return nil }
                }
                rest = rest.dropFirst()
            }
            if rest.first == "for" {
                let next = index + 1 < commands.count ? commands[index + 1].first : nil
                pending = next == "do" ? loop(Array(rest), id: index) : nil
                if let pending { found.headers[index] = pending.name }
            } else if segment(Array(rest)).program == "curl" {
                found.queries.append((index, stack.compactMap(\.self)))
            }
        }
        return stack.isEmpty ? found : nil
    }

    private static func loop(_ words: [String], id: Int) -> Loop? {
        guard words.count > 3, words[2] == "in",
              words[1].range(of: #"^[a-z][A-Za-z0-9_]*\z"#, options: .regularExpression) != nil else { return nil }
        let values = words.dropFirst(3).compactMap(literal)
        return values.count == words.count - 3 ? Loop(id: id, name: words[1], values: values) : nil
    }

    /// 列表里的一个词去引号后的值;不是纯字面的返回 nil。空格、`&`、`?` 只许在引号里
    private static func literal(_ word: String) -> String? {
        let quoted = word.count > 1 && ["\"", "'"].contains { word.hasPrefix($0) && word.hasSuffix($0) }
        let value = quoted ? String(word.dropFirst().dropLast()) : word
        let extra = quoted ? " &?" : ""
        let pattern = "^[A-Za-z0-9\\p{Han}_./:=%+,\(extra)-]+\\z"
        return value.range(of: pattern, options: .regularExpression) != nil ? value : nil
    }

    private static func segment(_ words: [String]) -> CommandSegment {
        CommandSegment(
            words: words.map { CommandSegment.unquoted(Substring($0)) }, piped: false, hereString: false,
            processInput: false, substitution: false, substitutedProgram: false
        )
    }

    // MARK: 换哪些

    /// 这条 curl 里能换的位置;有一种取值换完不是只查询的,整条不换
    private static func substitutable(_ words: [Range<String.Index>], _ loops: [Loop], in command: String) -> [Reference] {
        // xargs 还会从别处接参数上来
        guard !words.contains(where: { CommandSegment.isXargs(String(command[$0])) }) else { return [] }
        var references: [Reference] = []
        for word in words {
            guard let found = self.references(in: word, of: command, loops: loops) else { return [] }
            references += found
        }
        guard !references.isEmpty, let choices = combinations(references.map(\.loop)) else { return [] }
        let plain = choices.allSatisfy { choice in
            let substituted = words.map { word in
                replacing(references.filter { word.contains($0.range.lowerBound) }, with: choice, in: command, within: word)
            }
            let arguments = segment(substituted).arguments
            return arguments.allSatisfy { !$0.contains("$") && !$0.contains("`") } && RiskyCommand.isPlainQuery(arguments)
        }
        return plain ? references : []
    }

    /// 一个词里的 `$名`、`${名}`(单引号里的不算)。引号外的值带 `&`、`?`、空格会切出别的参数:返回 nil
    private static func references(in word: Range<String.Index>, of command: String, loops: [Loop]) -> [Reference]? {
        var found: [Reference] = []
        var quote: Character?
        var index = word.lowerBound
        while index < word.upperBound {
            let character = command[index]
            var next = command.index(after: index)
            if character == "\\", quote != "'", next < word.upperBound {
                next = command.index(after: next)
            } else if character == quote {
                quote = nil
            } else if quote == nil, character == "\"" || character == "'" {
                quote = character
            } else if character == "$", quote != "'" {
                let rest = command[next..<word.upperBound]
                if let (loop, length) = variable(rest, loops: loops) {
                    if rest.first != "{", isModified(rest.dropFirst(length)) { return nil }
                    next = command.index(next, offsetBy: length)
                    if quote == nil, loop.values.contains(where: { $0.contains { "&? ".contains($0) } }) { return nil }
                    found.append(Reference(range: index..<next, loop: loop))
                } else if rest.first == "$" {
                    next = command.index(after: next) // `$$` 是进程号,后面的字母不是变量名
                }
            }
            index = next
        }
        return found
    }

    /// zsh 的 `$名:s/…`、`$名[…]` 能把值改成别的
    private static func isModified(_ after: Substring) -> Bool {
        if after.first == "[" { return true }
        return after.first == ":" && after.dropFirst().first.map { $0.isLetter || $0 == "&" } == true
    }

    /// `$` 之后的部分是哪个循环变量、占几个字;同名取最里层
    private static func variable(_ rest: Substring, loops: [Loop]) -> (Loop, Int)? {
        let braced = rest.first == "{"
        let name = rest.dropFirst(braced ? 1 : 0).prefix { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        guard let loop = loops.last(where: { $0.name == name }) else { return nil }
        if !braced { return (loop, name.count) }
        return rest.dropFirst(name.count + 1).first == "}" ? (loop, name.count + 2) : nil
    }

    // MARK: 变量有没有在别处被动过

    private static func untouched(_ commands: [[String]], names: Set<String>, headers: Set<Int>) -> Bool {
        commands.enumerated().allSatisfy { index, words in
            let command = segment(words)
            if command.program == "source" || command.program == "." { return false }
            if words.contains(where: { word in names.contains { opensExpansion(word, $0) } }) { return false }
            if headers.contains(index) || command.program == "curl" { return true }
            return outsideInlineCode(words, command).allSatisfy { word in
                // 整个词比一遍,再按空白和 `<`、`>` 切开比:`q<文件`、`let "q = …"`
                let pieces = [CommandSegment.unquoted(Substring(word))] + CommandSegment.words(of: word)
                return !names.contains { name in pieces.contains { mentions($0, name) } }
            }
        }
    }

    /// `${名:=…}` 这类后面不直接接 `}` 的
    private static func opensExpansion(_ word: String, _ name: String) -> Bool {
        word.components(separatedBy: "${" + name).dropFirst().contains { !$0.hasPrefix("}") }
    }

    /// `read q`、`q=…`、`((q++))`、`printf -vq`、`print -rvq`
    private static func mentions(_ word: String, _ name: String) -> Bool {
        if CommandSegment.isShortFlag(word, containing: "v"), word.hasSuffix("v" + name) { return true }
        return word == name || ["=", "+", "[", "?", "--"].contains { word.hasPrefix(name + $0) }
    }

    /// 解释器的内联代码是它自己的语言,里面的同名词改不了 shell 变量
    private static func outsideInlineCode(_ words: [String], _ command: CommandSegment) -> [String] {
        guard CommandSegment.isInterpreter(command.program) else { return words }
        let flag = command.program.hasPrefix("python") ? "-c" : "-e"
        guard let option = words.firstIndex(of: flag), option + 1 < words.count else { return words }
        return Array(words[...option]) + Array(words[(option + 2)...])
    }

    // MARK: 代进去

    /// 用到的几个循环各取一个值的全部组合;超过上限返回 nil
    private static func combinations(_ loops: [Loop]) -> [[Int: String]]? {
        var choices: [[Int: String]] = [[:]]
        var seen: Set<Int> = []
        for loop in loops where seen.insert(loop.id).inserted {
            guard choices.count * loop.values.count <= limit else { return nil }
            choices = choices.flatMap { choice in
                loop.values.map { choice.merging([loop.id: $0]) { _, new in new } }
            }
        }
        return choices
    }

    private static func replacing(
        _ references: [Reference], with choice: [Int: String], in command: String, within: Range<String.Index>? = nil
    ) -> String {
        let bounds = within ?? command.startIndex..<command.endIndex
        var result = ""
        var copied = bounds.lowerBound
        for reference in references {
            result += command[copied..<reference.range.lowerBound]
            result += choice[reference.loop.id] ?? ""
            copied = reference.range.upperBound
        }
        return result + command[copied..<bounds.upperBound]
    }
}

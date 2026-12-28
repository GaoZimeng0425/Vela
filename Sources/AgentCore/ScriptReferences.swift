import Foundation

/// 一条命令会跑到的脚本文件:只认路径,不读文件(纯函数)
struct ScriptReference: Equatable {
    /// 依次试的绝对路径,第一个是普通文件的就是它
    let candidates: [String]
    /// 谁来跑(小写程序名);直接跑的是空串,看文件自己的 #!
    let runner: String
}

enum ScriptReferences {
    /// directories:相对路径从哪些目录找起;终端里打的不知道在哪,给空的。
    /// script:正文来自哪个脚本文件;里面的 $(dirname "$0") 换成它所在的目录,cd 到说不清的地方时也从那里找
    static func list(in command: String, home: String, directories: [String], script: String? = nil) -> [ScriptReference] {
        var plain = RiskyCommand.withoutDescriptorRedirects(CommitMessages.strip(command)).replacingOccurrences(of: "&>", with: ">")
        let own = script.map { ($0 as NSString).deletingLastPathComponent }
        if let own { plain = placing(own, in: plain) }
        var walk = Walk(home: home, directories: directories + [own].compactMap(\.self), fallback: [own].compactMap(\.self), values: assignments(in: plain))
        for words in ExecutedCommands.list(plain) { walk.read(words) }
        return walk.found
    }

    /// 脚本取自己所在目录的几种常见写法,换成真目录
    private static func placing(_ directory: String, in text: String) -> String {
        guard !directory.contains(where: { "\"'$` ".contains($0) }) else { return text }
        let own = NSRegularExpression.escapedTemplate(for: directory)
        return text
            .replacingOccurrences(of: #"\$\(\s*dirname\s+(--\s+)?"?\$(0|\{0\}|\{?BASH_SOURCE(\[0\])?(:-\$0)?\}?)"?\s*\)|\$\{(0|BASH_SOURCE(\[0\])?)%/\*\}|\$\{0:[aA]?:?h\}"#,
                                  with: own, options: .regularExpression)
            .replacingOccurrences(of: #"\$\(\s*cd\s+(?:-P\s+)?(?:--\s+)?"?([^"$()&;]+)"?\s*(?:>\s*/dev/null\s*)?&&\s*pwd(?:\s+-P)?\s*\)"#,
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
                    let reference = ScriptReference(candidates: path, runner: runner(program))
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

    /// 后面单独跟一个值的选项
    private static let valued: Set<String> = [
        "-W", "-X", "-o", "+o", "-O", "+O", "-I", "-C", "-E", "-d", "-z", "--conditions", "--env-file", "--loader", "--config", "--cwd", "--project",
    ]
    /// 后面的值自己就是要跑的代码文件
    private static let loading: Set<String> = ["-r", "--require", "--import", "--rcfile", "--init-file"]
    /// 代码就在命令里,或跑的是模块:后面的词都是参数
    private static let inline: Set<String> = ["-c", "-e", "-m", "-p", "--eval", "--print", "-"]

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
        while let word = rest.first {
            rest = rest.dropFirst()
            if word == "<" {
                if let input = rest.first { files.append(input) }
                rest = rest.dropFirst()
            } else if word.hasPrefix("<"), !word.hasPrefix("<<"), !word.hasPrefix("<(") {
                files.append(String(word.dropFirst()))
            } else if word.hasPrefix(">") || word.hasPrefix("<<") {
                if word == ">" || word == ">>" || word == "<<" || word == "<<<" { rest = rest.dropFirst() }
            } else if loading.contains(word) {
                if let value = rest.first { files.append(value) }
                rest = rest.dropFirst()
            } else if inline.contains(word), !(word == "-p" && CommandSegment.shells.contains(program)) {
                // 剩下的只可能还有 "< 文件"
                rest = rest.drop { $0 != "<" }
            } else if valued.contains(word) {
                rest = rest.dropFirst()
            } else if word.hasPrefix("-") || word.hasPrefix("+") || (["bun", "deno"].contains(program) && word == "run") {
                continue
            } else {
                // 第一个位置参数就是脚本,后面的是给它的参数。这几个还有不跑文件的子命令(swift build、bun install)
                if ["swift", "bun", "deno"].contains(program), !extensions.contains((word as NSString).pathExtension.lowercased()) { return files }
                return files + [word]
            }
        }
        return files
    }
}

import Foundation

/// 只查询的 curl:数据全拼进网址查询串、不读本机文件(ADR-0025 第 9 节 2026-12-28 修订)。
/// 只用来放宽「外传」,认不得的选项一律不算——漏认的代价只是照旧弹卡
extension RiskyCommand {
    private static let queryFlags: Set<Character> = Set("sSfLG")
    private static let queryValueFlags: Set<Character> = Set("moHwAXd")
    private static let queryOptions: Set<String> = [
        "--silent", "--show-error", "--fail", "--location", "--compressed", "--get",
    ]
    /// 带值的长选项 → 它的值按哪个短选项查
    private static let queryValueOptions: [String: Character] = [
        "--max-time": "m", "--connect-timeout": "m", "--retry": "m", "--retry-delay": "m", "--output": "o",
        "--write-out": "w", "--header": "H", "--user-agent": "A", "--request": "X", "--data": "d",
        "--data-raw": "d", "--data-urlencode": "d", "--data-binary": "d",
    ]

    private struct QueryOption {
        var gets = false
        /// 带值选项的字母;nil = 不带值
        var kind: Character?
        /// 连写在选项后面的值
        var attached: String?
    }

    static func isPlainQuery(_ arguments: [String]) -> Bool {
        // `{a,-d@文件}` 会展开成另外几个参数
        if arguments.contains(where: { $0.contains("{") || $0.contains("}") }) { return false }
        var rest = arguments[...]
        var gets = false
        var sendsData = false
        while let word = rest.popFirst() {
            guard word.hasPrefix("-") else {
                if mayGlob(word) { return false }
                continue
            }
            guard let option = queryOption(word) else { return false }
            gets = gets || option.gets
            guard let kind = option.kind else { continue }
            guard let value = option.attached ?? separateValue(&rest), allows(value, for: kind) else { return false }
            sendsData = sendsData || kind == "d"
        }
        return gets || !sendsData
    }

    /// 分开写的值。切词会丢掉空词(`-A "" -T 文件`),接下来那个以 `-` 开头的可能是另一个选项:不认
    private static func separateValue(_ rest: inout ArraySlice<String>) -> String? {
        guard let value = rest.popFirst(), !value.hasPrefix("-"), !mayGlob(value) else { return nil }
        return value
    }

    /// 通配出来的文件名可能以 `-` 开头
    private static func mayGlob(_ word: String) -> Bool {
        word.contains("*") || word.hasPrefix("?") || word.hasPrefix("[")
    }

    private static func queryOption(_ word: String) -> QueryOption? {
        if word.hasPrefix("--") {
            if queryOptions.contains(word) { return QueryOption(gets: word == "--get") }
            return queryValueOptions[word].map { QueryOption(kind: $0) }
        }
        let letters = word.dropFirst()
        guard !letters.isEmpty else { return nil }
        var option = QueryOption()
        for position in letters.indices {
            let letter = letters[position]
            if queryValueFlags.contains(letter) {
                let attached = String(letters[letters.index(after: position)...])
                option.kind = letter
                option.attached = attached.isEmpty ? nil : attached
                return option
            }
            guard queryFlags.contains(letter) else { return nil }
            option.gets = option.gets || letter == "G"
        }
        return option
    }

    private static func allows(_ value: String, for kind: Character) -> Bool {
        switch kind {
        case "X": return value.uppercased() == "GET"
        case "H", "w": return !value.hasPrefix("@") // `@文件`:把文件内容发出去
        case "d": // 只认「字面名=…」:`@文件`、`名@文件` 都会读文件
            guard let equals = value.firstIndex(of: "="), equals != value.startIndex else { return false }
            return !value[..<equals].contains("@")
        default: return true
        }
    }
}

/// 代码文件过一遍:每个字符串从哪一行起,每行的圆括号与方括号开合。只为认跨行的起进程写法,认不全没关系
struct SourceScan {
    struct Literal {
        /// 从 0 数
        let line: Int
        let value: String
    }

    private(set) var literals: [Literal] = []
    /// 每行净开了几层
    private(set) var depth: [Int]
    /// 每行净开了几层方括号(列表常常先写好、另一处才交给起进程的调用)
    private(set) var opens: [Int]

    init(_ lines: [String], comment: String) {
        depth = Array(repeating: 0, count: lines.count)
        opens = depth
        let text = Array(lines.joined(separator: "\n"))
        let mark = Array(comment)
        var line = 0
        var index = 0
        while index < text.count {
            let character = text[index]
            if character == "\n" {
                line += 1
                index += 1
            } else if text[index...].starts(with: mark) {
                while index < text.count, text[index] != "\n" { index += 1 }
            } else if "\"'`".contains(character), let found = Self.string(in: text, at: index) {
                literals.append(Literal(line: line, value: found.value))
                line += found.value.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
                index = found.end
            } else {
                if character == "(" || character == "[" { depth[line] += 1 }
                if character == ")" || character == "]" { depth[line] -= 1 }
                if character == "[" { opens[line] += 1 }
                if character == "]" { opens[line] -= 1 }
                index += 1
            }
        }
    }

    /// 从引号起读一个字符串;单双引号的不跨行。没合上的给 nil,当普通字符
    private static func string(in text: [Character], at start: Int) -> (value: String, end: Int)? {
        let quote = text[start]
        let triple = quote != "`" && text[start...].starts(with: [quote, quote, quote])
        let length = triple ? 3 : 1
        let spans = triple || quote == "`"
        var index = start + length
        while index < text.count {
            if text[index] == "\\" {
                index += 2
                continue
            }
            if text[index] == "\n", !spans { return nil }
            if text[index...].starts(with: repeatElement(quote, count: length)) {
                return (String(text[(start + length)..<index]), index + length)
            }
            index += 1
        }
        return nil
    }
}

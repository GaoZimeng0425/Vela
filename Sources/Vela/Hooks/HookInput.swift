import AgentCore
import Foundation

/// 把规则里的参数模板按事件载荷填好。写法照 Claude Code:字符串值里的 `${路径}` 从载荷里取,路径按 `.` 一段段下钻,
/// 对象按键、数组按下标(`calls.0.name`)。整串就是一个占位符时,取到的值原样放进去(对象、数组也是);
/// 夹在文字里的转成 JSON 文本接上。取不到的抛 `HookInput.Missing`,这一条规则当失败。
/// 不支持嵌套占位符,也没有转义写法:参数里要出现 `${` 这几个字符的写不进来
enum HookInput {
    /// 载荷里没有这个路径
    struct Missing: Error, Equatable, CustomStringConvertible {
        let path: String
        var description: String { "载荷里没有「\(path)」" }
    }

    static func fill(_ template: JSONValue, from input: JSONValue) throws -> JSONValue {
        switch template {
        case .string(let text): return try substitute(text, in: input)
        case .array(let items): return .array(try items.map { try fill($0, from: input) })
        case .object(let fields): return .object(try fields.mapValues { try fill($0, from: input) })
        case let other: return other
        }
    }

    private static func substitute(_ text: String, in input: JSONValue) throws -> JSONValue {
        // 整串就是一个占位符:`${a.b}`
        if text.hasPrefix("${"), text.hasSuffix("}"), text.count > 3 {
            let inside = text.dropFirst(2).dropLast()
            if !inside.contains("${") { return try lookup(inside, in: input) }
        }
        // 夹在文字里的:一个个换;没有闭合括号的照原样留着
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}") else {
                out += "${"
                return .string(out + after)
            }
            out += try lookup(after[..<close.lowerBound], in: input).text
            rest = after[close.upperBound...]
        }
        return .string(out + rest)
    }

    private static func lookup(_ path: some StringProtocol, in input: JSONValue) throws -> JSONValue {
        let keys = path.split(separator: ".")
        guard !keys.isEmpty else { throw Missing(path: String(path)) }
        var value = input
        for key in keys {
            switch value {
            case .object(let fields):
                guard let next = fields[String(key)] else { throw Missing(path: String(path)) }
                value = next
            case .array(let items):
                guard let index = Int(key), items.indices.contains(index) else { throw Missing(path: String(path)) }
                value = items[index]
            default:
                throw Missing(path: String(path))
            }
        }
        return value
    }
}

private extension JSONValue {
    /// 拼进文字里的写法:字符串就是它自己,其余是 JSON 文本
    var text: String { stringValue ?? encoded() }
}

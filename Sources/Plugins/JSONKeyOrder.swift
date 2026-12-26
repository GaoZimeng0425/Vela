import Foundation

/// 清单里某个对象的键按书写顺序。`JSONSerialization` 读出来的字典没有顺序,参数表要照作者写的排
enum JSONKeyOrder {
    /// 数组里的每一个
    static let each = "*"

    /// `data` 已经读得成 JSON(调用方先验过,层数也限过);`path` 是一路上的键
    static func keys(_ data: Data, at path: [String]) -> [String] {
        let bytes = [UInt8](data)
        var found: [String] = []
        // 每层容器一项:它在上一层里叫什么;数组里的叫 `each`
        var stack: [(name: String, isArray: Bool)] = []
        var pending: String?
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                let name = stack.last?.isArray == true ? each : pending ?? ""
                stack.append((name, bytes[index] == UInt8(ascii: "[")))
                pending = nil
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                _ = stack.popLast()
            case UInt8(ascii: "\""):
                let end = closingQuote(bytes, from: index)
                if nextSignificant(bytes, after: end) == UInt8(ascii: ":") {
                    let key = text(bytes[index...end])
                    pending = key
                    if stack.dropFirst().map(\.name) == path { found.append(key) }
                }
                index = end
            default:
                break
            }
            index += 1
        }
        return found
    }

    private static func closingQuote(_ bytes: [UInt8], from start: Int) -> Int {
        var index = start + 1
        while index < bytes.count - 1, bytes[index] != UInt8(ascii: "\"") {
            index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
        }
        return min(index, bytes.count - 1)
    }

    private static func nextSignificant(_ bytes: [UInt8], after index: Int) -> UInt8? {
        bytes[(index + 1)...].first { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }
    }

    private static func text(_ quoted: ArraySlice<UInt8>) -> String {
        let value = try? JSONSerialization.jsonObject(with: Data(quoted), options: .fragmentsAllowed)
        return value as? String ?? ""
    }
}

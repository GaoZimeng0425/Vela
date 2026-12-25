import Foundation

/// 清单里读 JSON 的几样小工具
enum PluginJSON {
    /// 读成对象;读不出时带上大概在第几行
    static func object(_ data: Data, file: String) throws(PluginManifestError) -> [String: Any] {
        // 后面处理这些内容的代码是递归的:嵌套太深会让应用崩掉,装着就每次启动都崩。按字节数层数只对 UTF-8 成立
        if data.contains(0) { throw .malformed(place: file, reason: "要用 UTF-8,里面不能有 0x00 字节") }
        if JSONDepth.isTooDeep(data) { throw .malformed(place: file, reason: "JSON 嵌套超过 \(JSONDepth.limit) 层") }
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: data)
        } catch {
            let info = (error as NSError).userInfo
            let index = min(max(info["NSJSONSerializationErrorIndex"] as? Int ?? 0, 0), data.count)
            let line = data.prefix(index).count(where: { $0 == UInt8(ascii: "\n") }) + 1
            let reason = info[NSDebugDescriptionErrorKey] as? String ?? "不是合法的 JSON"
            throw .unreadable(file: file, line: line, reason: reason)
        }
        guard let object = value as? [String: Any] else { throw .malformed(place: file, reason: "最外层要是一个对象") }
        return object
    }

    /// JSON 的 true/false;数字 1、0 不算
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// JSON 的数字;true/false 不算
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    static func strings(_ value: Any?, place: String) throws(PluginManifestError) -> [String] {
        guard let value else { return [] }
        guard let list = value as? [String] else { throw .malformed(place: place, reason: "要是一组文字") }
        return list
    }

    static func stringMap(_ value: Any?, place: String) throws(PluginManifestError) -> [String: String] {
        guard let value else { return [:] }
        guard let map = value as? [String: String] else { throw .malformed(place: place, reason: "值都要是文字") }
        return map
    }
}

/// 插件名与 services 名的规则
public enum PluginName {
    public static func isValid(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    static func isValidAction(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

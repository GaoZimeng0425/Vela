import Foundation

/// 要用户填的一个值
public enum PluginValue: Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case list([String])

    /// 代入清单时的写法;多值用英文逗号连起来
    public var text: String {
        switch self {
        case let .string(value): value
        case let .number(value):
            value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        case let .bool(value): String(value)
        case let .list(values): values.joined(separator: ",")
        }
    }

    /// 从 JSON 读出来的值;别的形状给 nil
    init?(json: Any) {
        if let value = json as? String {
            self = .string(value)
        } else if let value = PluginJSON.bool(json) {
            self = .bool(value)
        } else if let value = PluginJSON.number(json) {
            self = .number(value)
        } else if let value = json as? [String] {
            self = .list(value)
        } else {
            return nil
        }
    }

    var json: Any {
        switch self {
        case let .string(value): value
        case let .number(value): value.rounded() == value && abs(value) < 1e15 ? Int64(value) as Any : value
        case let .bool(value): value
        case let .list(values): values
        }
    }
}

/// 参数指的路径现在是什么
public enum PluginFileKind: Sendable, Equatable {
    case file, directory
}

public struct PluginParameter: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case string, number, boolean, directory, file
    }

    public let key: String
    public let type: Kind
    public let title: String
    public let summary: String
    public let required: Bool
    public let sensitive: Bool
    public let multiple: Bool
    public let defaultValue: PluginValue?
    public let minimum: Double?
    public let maximum: Double?
    public let options: [String]?

    /// 值已经在钥匙串里的,清单现在怎么说都按敏感的对待
    public func markedSensitive() -> PluginParameter {
        PluginParameter(key: key, type: type, title: title, summary: summary, required: required, sensitive: true,
                        multiple: multiple, defaultValue: defaultValue, minimum: minimum, maximum: maximum, options: options)
    }

    /// 清单里用了、但没声明的 ${变量}:带默认值的选填,没有的必填;是什么不知道,一律当密钥存
    static func undeclared(_ name: String, defaultText: String? = nil) -> PluginParameter {
        PluginParameter(
            key: name, type: .string, title: name, summary: "清单没说这是什么,看插件的 README",
            required: defaultText == nil, sensitive: true, multiple: false,
            defaultValue: defaultText.map(PluginValue.string), minimum: nil, maximum: nil, options: nil
        )
    }

    /// 填得对不对;对就是 nil。`kind` 查路径现在是什么
    public func problem(with value: PluginValue?, kind: (String) -> PluginFileKind?) -> String? {
        guard let value, !value.text.isEmpty else {
            // 有默认值就不算缺,与 PluginResolver.missing 一致
            return required && (defaultValue?.text ?? "").isEmpty ? "必填" : nil
        }
        if case let .list(items) = value {
            guard multiple else { return "只能填一个值" }
            if items.contains(where: { $0.contains(",") }) { return "单个值里不能有逗号" }
        }
        switch type {
        case .number: return numberProblem(value)
        case .boolean: return ["true", "false"].contains(value.text) ? nil : "只能是开或关"
        case .directory: return kind(value.text) == .directory ? nil : "这个文件夹不存在"
        case .file: return kind(value.text) == .file ? nil : "这个文件不存在"
        case .string: return optionProblem(value)
        }
    }

    /// 多选的逐项对
    private func optionProblem(_ value: PluginValue) -> String? {
        guard let options else { return nil }
        let chosen: [String] = switch value {
        case let .list(items): items
        default: multiple ? value.text.split(separator: ",").map(String.init) : [value.text]
        }
        return chosen.allSatisfy(options.contains) ? nil : "只能从这几个里选:\(options.joined(separator: "、"))"
    }

    private func numberProblem(_ value: PluginValue) -> String? {
        let wanted: String
        let low = minimum.map { PluginValue.number($0).text }
        let high = maximum.map { PluginValue.number($0).text }
        switch (low, high) {
        case let (low?, high?): wanted = "要填 \(low) 到 \(high) 之间的数"
        case let (low?, nil): wanted = "要填不小于 \(low) 的数"
        case let (nil, high?): wanted = "要填不大于 \(high) 的数"
        case (nil, nil): wanted = "要填一个数"
        }
        if case .bool = value { return wanted }
        guard let number = Double(value.text), number.isFinite else { return wanted }
        if let minimum, number < minimum { return wanted }
        if let maximum, number > maximum { return wanted }
        return nil
    }
}

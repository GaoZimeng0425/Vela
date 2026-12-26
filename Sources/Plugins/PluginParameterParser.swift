import Foundation

/// userConfig 与 channels 里的 userConfig(官方格式,认不得的字段算错),外加没声明的 ${变量}
enum PluginParameterParser {
    private static let fields = ["type", "title", "description", "required", "default", "options", "multiple", "sensitive", "min", "max"]

    static func parameters(_ value: Any?) throws(PluginManifestError) -> [PluginParameter] {
        guard let value else { return [] }
        guard let entries = value as? [String: Any] else { throw .malformed(place: "userConfig", reason: "要是一个对象") }
        return try entries.keys.sorted().map { key throws(PluginManifestError) in try parameter(key, entries[key]) }
    }

    static func channels(_ value: Any?) throws(PluginManifestError) -> [PluginParameter] {
        guard let value else { return [] }
        guard let entries = value as? [[String: Any]] else { throw .malformed(place: "channels", reason: "要是一组对象") }
        var result: [PluginParameter] = []
        for entry in entries {
            if let field = entry.keys.sorted().first(where: { !["server", "displayName", "userConfig"].contains($0) }) {
                throw .malformed(place: "channels", reason: "有不认识的字段「\(field)」")
            }
            result += try parameters(entry["userConfig"])
        }
        return result
    }

    private static func parameter(_ key: String, _ value: Any?) throws(PluginManifestError) -> PluginParameter {
        func wrong(_ reason: String) -> PluginManifestError {
            .parameter(key: key, reason: reason)
        }
        let isIdentifier = key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        guard !key.isEmpty, isIdentifier, key.first?.isNumber == false else { throw wrong("名字只能是字母、数字和下划线,不以数字开头") }
        guard let entry = value as? [String: Any] else { throw wrong("要是一个对象") }
        if let field = entry.keys.sorted().first(where: { !fields.contains($0) }) { throw wrong("有不认识的字段「\(field)」") }
        guard let type = (entry["type"] as? String).flatMap(PluginParameter.Kind.init(rawValue:)) else {
            throw wrong("type 只能是 string、number、boolean、directory、file")
        }
        guard let title = (entry["title"] as? String).map(PluginText.line) else { throw wrong("缺 title") }
        guard let summary = (entry["description"] as? String).map(PluginText.block) else { throw wrong("缺 description") }

        var flags: [String: Bool] = [:]
        for name in ["required", "sensitive", "multiple"] {
            guard let raw = entry[name] else { continue }
            guard let flag = PluginJSON.bool(raw) else { throw wrong("\(name) 只能写 true 或 false") }
            flags[name] = flag
        }
        var bounds: [String: Double] = [:]
        for name in ["min", "max"] {
            guard let raw = entry[name] else { continue }
            guard type == .number else { throw wrong("只有 number 能写 min 和 max") }
            guard let number = PluginJSON.number(raw) else { throw wrong("\(name) 要是一个数") }
            bounds[name] = number
        }
        if let low = bounds["min"], let high = bounds["max"], low > high { throw wrong("min 比 max 大") }
        let multiple = flags["multiple"] ?? false
        if multiple, type != .string { throw wrong("只有 string 能写 multiple") }

        var options: [String]?
        if let raw = entry["options"] {
            guard let list = raw as? [String], !list.isEmpty, type == .string else { throw wrong("options 要是一组不空的文字") }
            options = list.map(PluginText.line)
        }
        var defaultValue: PluginValue?
        if let raw = entry["default"] {
            guard let found = PluginValue(json: raw), matches(found, type: type, multiple: multiple) else {
                throw wrong("default 和 type 对不上")
            }
            defaultValue = found
        }
        return PluginParameter(
            key: key, type: type, title: title, summary: summary, required: flags["required"] ?? false,
            sensitive: flags["sensitive"] ?? false, multiple: multiple, defaultValue: defaultValue,
            minimum: bounds["min"], maximum: bounds["max"], options: options
        )
    }

    private static func matches(_ value: PluginValue, type: PluginParameter.Kind, multiple: Bool) -> Bool {
        switch (value, type) {
        case (.string, .string), (.string, .directory), (.string, .file), (.number, .number), (.bool, .boolean): true
        case (.list, .string): multiple
        default: false
        }
    }

    /// 按清单里写的顺序排:先 userConfig,再 channels 里的;清单没声明、从 ${变量} 补出来的排在后面,按名字
    static func ordered(_ parameters: [PluginParameter], manifest: Data) -> [PluginParameter] {
        let written = JSONKeyOrder.keys(manifest, at: ["userConfig"])
            + JSONKeyOrder.keys(manifest, at: ["channels", JSONKeyOrder.each, "userConfig"])
        let position = Dictionary(written.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        return parameters.sorted {
            (position[$0.key] ?? written.count, $0.key) < (position[$1.key] ?? written.count, $1.key)
        }
    }

    /// 清单里五处引用了什么:${user_config.X} 必须声明过;别的 ${变量} 补成参数
    static func withUndeclared(
        _ declared: [PluginParameter], services: [PluginProcessSpec], servers: [PluginServer]
    ) throws(PluginManifestError) -> [PluginParameter] {
        var byKey = Dictionary(declared.map { ($0.key, $0) }) { first, _ in first }
        // 参数与引用都可能成千上万,逐个线性找会是平方
        let declaredKeys = Set(declared.map(\.key))
        let texts = services.flatMap { [$0.command] + $0.arguments + $0.environment.sorted { $0.key < $1.key }.map(\.value) }
            + servers.flatMap(templates)
        for case let .reference(name, defaultText) in texts.flatMap(PluginTemplate.segments) {
            if let key = PluginTemplate.configKey(name) {
                guard declaredKeys.contains(key) else { throw .undefinedParameter(key) }
            } else if !PluginTemplate.isBuiltin(name), !name.contains("."), !declaredKeys.contains(name) {
                // 同一个变量有一处没写默认值,就算必填
                if byKey[name] == nil || defaultText == nil {
                    byKey[name] = .undeclared(name, defaultText: defaultText)
                }
            }
        }
        return byKey.values.sorted { $0.key < $1.key }
    }

    private static func templates(_ server: PluginServer) -> [String] {
        switch server.transport {
        case let .stdio(command, arguments, environment):
            [command] + arguments + environment.sorted { $0.key < $1.key }.map(\.value)
        case let .http(url, headers):
            [url] + headers.sorted { $0.key < $1.key }.map(\.value)
        }
    }
}

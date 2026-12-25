import Foundation

/// `services` 与里面的 `actions`:Vela 自己加的字段,认不得的算错
enum PluginServiceParser {
    static func services(_ value: Any?) throws(PluginManifestError) -> [PluginProcessSpec] {
        guard let value else { return [] }
        guard let entries = value as? [String: Any] else { throw .malformed(place: "services", reason: "要是一个对象") }
        var seen = Set<String>()
        var result: [PluginProcessSpec] = []
        for name in entries.keys.sorted() {
            let spec = try service(name, entries[name])
            for action in spec.actions where !seen.insert(action.name).inserted {
                throw .duplicateAction(action.name)
            }
            result.append(spec)
        }
        return result
    }

    private static func service(_ name: String, _ value: Any?) throws(PluginManifestError) -> PluginProcessSpec {
        let place = "services.\(name)"
        guard PluginName.isValid(name) else { throw .malformed(place: place, reason: "名字只能是小写字母、数字和连字符,最多 32 个字") }
        guard let entry = value as? [String: Any] else { throw .malformed(place: place, reason: "要是一个对象") }
        if let field = entry.keys.sorted().first(where: { !["command", "args", "env", "actions"].contains($0) }) {
            throw .unknownServiceField(service: name, field: field)
        }
        guard let command = entry["command"] as? String, !command.isEmpty else {
            throw .malformed(place: place, reason: "缺 command")
        }
        guard let actions = (entry["actions"] ?? [Any]()) as? [[String: Any]] else {
            throw .malformed(place: place + ".actions", reason: "要是一组对象")
        }
        return try PluginProcessSpec(
            name: name, command: command,
            arguments: PluginJSON.strings(entry["args"], place: place + ".args"),
            environment: PluginJSON.stringMap(entry["env"], place: place + ".env"),
            actions: actions.map { item throws(PluginManifestError) in try action(item, service: name) }
        )
    }

    private static func action(_ entry: [String: Any], service: String) throws(PluginManifestError) -> PluginAction {
        let name = entry["name"] as? String ?? ""
        guard PluginName.isValidAction(name) else { throw .actionName(service: service, action: name) }
        let known = ["name", "description", "inputSchema", "permission", "answers"]
        if let field = entry.keys.sorted().first(where: { !known.contains($0) }) {
            throw .unknownActionField(action: name, field: field)
        }
        guard let summary = (entry["description"] as? String).map(PluginText.block), !summary.isEmpty else {
            throw .malformed(place: "动作「\(name)」", reason: "缺 description")
        }
        var suggested: PluginPermission?
        if let value = entry["permission"] {
            guard let choice = (value as? String).flatMap(PluginPermission.init(rawValue:)), choice != .follow else {
                throw .actionPermission(name)
            }
            suggested = choice
        }
        var answers = false
        if let value = entry["answers"] {
            guard let flag = PluginJSON.bool(value) else { throw .actionAnswers(name) }
            answers = flag
        }
        return try PluginAction(name: name, summary: summary, inputSchema: schema(entry["inputSchema"], action: name),
                                answers: answers, suggested: suggested)
    }

    /// 必须是 "type": "object";写 {} 当没有参数
    private static func schema(_ value: Any?, action: String) throws(PluginManifestError) -> Data {
        guard var object = value as? [String: Any] else { throw .actionSchema(action) }
        if object.isEmpty { object = ["type": "object", "properties": [String: Any]()] }
        let names = (object["properties"] as? [String: Any])?.keys.sorted() ?? []
        if let bad = names.first(where: { !isParameterName($0) }) {
            throw .malformed(place: "动作「\(action)」", reason: "参数名「\(PluginText.line(String(bad.prefix(64))))」"
                + "只能是字母、数字、下划线、连字符和点,1 到 64 个")
        }
        guard object["type"] as? String == "object",
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw .actionSchema(action) }
        return data
    }

    private static func isParameterName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }
}

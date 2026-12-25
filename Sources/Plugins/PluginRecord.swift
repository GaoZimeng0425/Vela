import Foundation

/// 一个插件的 state.json:Vela 写的,从哪来、开没开、参数(设计 b.2)
public struct PluginRecord: Sendable, Equatable {
    public let title: String?
    public let source: PluginSource
    public let installedAt: String?
    public let enabled: Bool
    /// 密钥的值写成 ${keychain},这个模块原样带着
    public let values: [String: PluginValue]
    public let reportInstruction: String?

    public init(title: String? = nil, source: PluginSource, installedAt: String? = nil, enabled: Bool,
                values: [String: PluginValue] = [:], reportInstruction: String? = nil) {
        self.title = title
        self.source = source
        self.installedAt = installedAt
        self.enabled = enabled
        self.values = values
        self.reportInstruction = reportInstruction
    }

    func with(enabled: Bool? = nil, values: [String: PluginValue]? = nil) -> PluginRecord {
        PluginRecord(title: title, source: source, installedAt: installedAt, enabled: enabled ?? self.enabled,
                     values: values ?? self.values, reportInstruction: reportInstruction)
    }
}

/// state.json 读不出的原因
struct PluginRecordError: Error {
    let reason: String
}

extension PluginRecord {
    private static let fields = ["version", "title", "source", "installedAt", "enabled", "values", "reportInstruction"]

    /// 认不得的字段算读不出:写了却没人理的设定(例如这一版还不管的权限)不能当没看见
    static func decode(_ data: Data) throws(PluginRecordError) -> PluginRecord {
        let object: [String: Any]
        do {
            object = try PluginJSON.object(data, file: "state.json")
        } catch {
            throw PluginRecordError(reason: error.message)
        }
        if let field = object.keys.sorted().first(where: { !fields.contains($0) }) {
            throw PluginRecordError(reason: "有不认识的字段「\(field)」")
        }
        guard PluginJSON.number(object["version"]) == 1 else { throw PluginRecordError(reason: "version 只认得 1") }
        guard let enabled = PluginJSON.bool(object["enabled"]) else { throw PluginRecordError(reason: "缺 enabled") }
        let source = try source(object["source"])
        guard let raw = (object["values"] ?? [String: Any]()) as? [String: Any] else {
            throw PluginRecordError(reason: "values 要是一个对象")
        }
        var values: [String: PluginValue] = [:]
        for (key, item) in raw {
            guard let value = PluginValue(json: item) else { throw PluginRecordError(reason: "values.\(key) 的值认不得") }
            values[key] = value
        }
        return try PluginRecord(
            title: text(object, "title"), source: source, installedAt: text(object, "installedAt"),
            enabled: enabled, values: values, reportInstruction: text(object, "reportInstruction")
        )
    }

    /// 可不写;写了就要是文字。当没写的话,下次保存原文就没了
    private static func text(_ object: [String: Any], _ key: String, in place: String = "") throws(PluginRecordError) -> String? {
        guard let value = object[key] else { return nil }
        guard let text = value as? String else { throw PluginRecordError(reason: "\(place)\(key) 要是文字") }
        return text
    }

    private static func source(_ value: Any?) throws(PluginRecordError) -> PluginSource {
        let wrong = PluginRecordError(reason: "source 写得不对")
        guard let object = value as? [String: Any] else { throw wrong }
        let known: [String]
        switch object["kind"] as? String {
        case "folder": known = ["kind", "path"]
        case "github": known = ["kind", "repo", "path", "ref", "commit"]
        default: throw wrong
        }
        if let field = object.keys.sorted().first(where: { !known.contains($0) }) {
            throw PluginRecordError(reason: "source 里有不认识的字段「\(field)」")
        }
        for key in known {
            _ = try text(object, key, in: "source.")
        }
        guard let source = PluginSource(json: object) else { throw wrong }
        return source
    }

    func encoded() throws -> Data {
        var object: [String: Any] = [
            "version": 1, "source": source.json, "enabled": enabled, "values": values.mapValues(\.json),
        ]
        object["title"] = title
        object["installedAt"] = installedAt
        object["reportInstruction"] = reportInstruction
        // NaN、无穷大会让 JSONSerialization 抛 Objective-C 异常,直接崩进程
        guard JSONSerialization.isValidJSONObject(object) else { throw PluginRecordError(reason: "有写不进 JSON 的数") }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}

extension PluginSource {
    init?(json: [String: Any]) {
        switch json["kind"] as? String {
        case "folder":
            guard let path = json["path"] as? String, path.hasPrefix("/") else { return nil }
            self = .folder(path)
        case "github":
            guard let repo = json["repo"] as? String else { return nil }
            self = .github(GitHub(repo: repo, path: json["path"] as? String ?? "",
                                  ref: json["ref"] as? String, commit: json["commit"] as? String))
        default:
            return nil
        }
    }

    var json: [String: Any] {
        switch self {
        case let .folder(path):
            return ["kind": "folder", "path": path]
        case let .github(source):
            var object: [String: Any] = ["kind": "github", "repo": source.repo, "path": source.path]
            object["ref"] = source.ref
            object["commit"] = source.commit
            return object
        }
    }
}

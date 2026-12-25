import Foundation

/// 清单里的 `${…}`:拆成原文与引用两种段
enum PluginTemplate {
    enum Segment: Equatable {
        case literal(String)
        case reference(name: String, defaultText: String?)
    }

    static let builtins = ["CLAUDE_PLUGIN_ROOT", "CLAUDE_PLUGIN_DATA", "CLAUDE_PROJECT_DIR",
                           "HOME", "USER", "PATH", "TMPDIR", "SHELL", "LANG"]

    static func isBuiltin(_ name: String) -> Bool {
        builtins.contains(name)
    }

    static func configKey(_ name: String) -> String? {
        name.hasPrefix("user_config.") ? String(name.dropFirst("user_config.".count)) : nil
    }

    /// 不是「${变量}」「${变量:-默认}」写法的原样留着
    static func segments(_ text: String) -> [Segment] {
        var result: [Segment] = []
        var literal = ""
        var rest = Substring(text)
        while let start = rest.range(of: "${") {
            literal += rest[..<start.lowerBound]
            guard let (segment, after) = reference(rest[start.upperBound...]) else {
                literal += "${"
                rest = rest[start.upperBound...]
                continue
            }
            if !literal.isEmpty { result.append(.literal(literal)) }
            literal = ""
            result.append(segment)
            rest = after
        }
        literal += rest
        if !literal.isEmpty { result.append(.literal(literal)) }
        return result
    }

    /// `body` 是 `${` 之后的部分;默认值里成对的花括号算它自己的
    private static func reference(_ body: Substring) -> (Segment, Substring)? {
        let name = body.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }
        guard let first = name.first, !first.isNumber, first != "." else { return nil }
        var rest = body[name.endIndex...]
        if rest.first == "}" { return (.reference(name: String(name), defaultText: nil), rest.dropFirst()) }
        guard rest.hasPrefix(":-") else { return nil }
        rest = rest.dropFirst(2)
        var depth = 0
        for index in rest.indices {
            if rest[index] == "{" { depth += 1 }
            guard rest[index] == "}" else { continue }
            if depth == 0 {
                return (.reference(name: String(name), defaultText: String(rest[..<index])), rest[rest.index(after: index)...])
            }
            depth -= 1
        }
        return nil
    }
}

/// 把真值填进进程与服务的定义。只填一遍:值里的 `${…}` 原样到达
public struct PluginResolver: Sendable {
    private let values: [String: String]
    private let builtins: [String: String]
    /// 必填却没填的参数
    public let missing: [String]

    /// `values` 里是真值(钥匙串记号由调用方先换掉);`system` 是系统里那几个变量
    public init(parameters: [PluginParameter], values: [String: PluginValue], root: URL, data: URL, system: [String: String]) {
        var filled: [String: String] = [:]
        for parameter in parameters {
            let given = values[parameter.key].map(\.text).flatMap { $0.isEmpty ? nil : $0 }
            filled[parameter.key] = given ?? parameter.defaultValue?.text
        }
        self.values = filled
        missing = parameters.filter { $0.required && (filled[$0.key] ?? "").isEmpty }.map(\.key)
        var builtins = system.filter { PluginTemplate.isBuiltin($0.key) }
        builtins["CLAUDE_PLUGIN_ROOT"] = root.path
        builtins["CLAUDE_PLUGIN_DATA"] = data.path
        builtins["CLAUDE_PROJECT_DIR"] = system["HOME"]
        self.builtins = builtins
    }

    public func resolve(_ spec: PluginProcessSpec) -> PluginProcessSpec {
        PluginProcessSpec(
            name: spec.name, command: fill(spec.command), arguments: spec.arguments.map(fill),
            environment: environment(spec.environment), actions: spec.actions
        )
    }

    public func resolve(_ server: PluginServer) -> PluginServer {
        let transport: PluginServer.Transport = switch server.transport {
        case let .stdio(command, arguments, variables):
            .stdio(command: fill(command), arguments: arguments.map(fill), environment: environment(variables))
        case let .http(url, headers):
            // 引用了没填的选填参数的请求头整条不带
            .http(url: fill(url), headers: headers.filter { !hasUnfilled($0.value) }.mapValues(fill))
        }
        return PluginServer(name: server.name, transport: transport, presetClientID: server.presetClientID)
    }

    /// 三个插件变量同时作为环境变量给进程;清单里写了同名的,以清单为准
    private func environment(_ declared: [String: String]) -> [String: String] {
        let own = builtins.filter { $0.key.hasPrefix("CLAUDE_") }
        return own.merging(declared.mapValues(fill)) { _, written in written }
    }

    private func value(_ name: String) -> String? {
        builtins[name] ?? values[PluginTemplate.configKey(name) ?? name]
    }

    private func fill(_ text: String) -> String {
        PluginTemplate.segments(text).map { segment in
            switch segment {
            case let .literal(literal): literal
            case let .reference(name, defaultText): value(name) ?? defaultText ?? ""
            }
        }.joined()
    }

    private func hasUnfilled(_ text: String) -> Bool {
        PluginTemplate.segments(text).contains { segment in
            guard case let .reference(name, defaultText) = segment else { return false }
            return value(name) == nil && defaultText == nil
        }
    }
}

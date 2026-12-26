import Foundation

/// 清单里的 `${…}`:拆成原文与引用两种段
enum PluginTemplate {
    enum Segment: Equatable {
        case literal(String)
        case reference(name: String, defaultText: String?)
    }

    static let builtins = ["CLAUDE_PLUGIN_ROOT", "CLAUDE_PLUGIN_DATA", "CLAUDE_PROJECT_DIR",
                           "HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "SHELL", "LANG"]

    static func isBuiltin(_ name: String) -> Bool {
        builtins.contains(name)
    }

    static func configKey(_ name: String) -> String? {
        name.hasPrefix("user_config.") ? String(name.dropFirst("user_config.".count)) : nil
    }

    /// 带点又不是 user_config 的(例如 env.X):不认识的写法
    static func isUnknownForm(_ name: String) -> Bool {
        name.contains(".") && configKey(name) == nil
    }

    /// 这些字里引用到的名字,按先后、不重复。和系统变量同名的也算:系统里没有那个变量时,代进去的是参数的默认值
    static func keys(in texts: [String]) -> [String] {
        var keys: [String] = []
        var seen: Set<String> = [] // 清单是别人写的,引用可能成千上万:逐个比会是平方
        for text in texts {
            for case let .reference(name, _) in segments(text) {
                let key = configKey(name) ?? name
                if seen.insert(key).inserted { keys.append(key) }
            }
        }
        return keys
    }

    /// 不是「${变量}」「${变量:-默认}」写法的原样留着。花括号先一遍配好,整体是线性的:清单是别人写的
    static func segments(_ text: String) -> [Segment] {
        let bytes = Array(text.utf8)
        let closing = closingBraces(bytes)
        var result: [Segment] = []
        var literalStart = 0
        var index = 0
        while index + 1 < bytes.count {
            guard bytes[index] == UInt8(ascii: "$"), bytes[index + 1] == UInt8(ascii: "{") else {
                index += 1
                continue
            }
            guard let (segment, end) = reference(bytes, open: index + 1, closing: closing) else {
                index += 2
                continue
            }
            if literalStart < index { result.append(.literal(string(bytes[literalStart..<index]))) }
            result.append(segment)
            index = end
            literalStart = end
        }
        if literalStart < bytes.count { result.append(.literal(string(bytes[literalStart...]))) }
        return result
    }

    /// 左花括号的位置 → 配上它的右花括号的位置
    private static func closingBraces(_ bytes: [UInt8]) -> [Int: Int] {
        var open: [Int] = []
        var pairs: [Int: Int] = [:]
        for (index, byte) in bytes.enumerated() {
            if byte == UInt8(ascii: "{") {
                open.append(index)
            } else if byte == UInt8(ascii: "}"), let start = open.popLast() {
                pairs[start] = index
            }
        }
        return pairs
    }

    /// `open` 是 `${` 里那个花括号;返回这一段和它之后的位置。默认值里成对的花括号算它自己的
    private static func reference(_ bytes: [UInt8], open: Int, closing: [Int: Int]) -> (Segment, Int)? {
        var index = open + 1
        while index < bytes.count, isNameByte(bytes[index]) {
            index += 1
        }
        let name = bytes[(open + 1)..<index]
        guard let first = name.first, first != UInt8(ascii: "."), !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first),
              index < bytes.count
        else { return nil }
        if bytes[index] == UInt8(ascii: "}") { return (.reference(name: string(name), defaultText: nil), index + 1) }
        guard bytes[index] == UInt8(ascii: ":"), index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "-"),
              let close = closing[open]
        else { return nil }
        return (.reference(name: string(name), defaultText: string(bytes[(index + 2)..<close])), close + 1)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "."): true
        default: false
        }
    }

    private static func string(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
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

    /// 三个插件变量同时作为环境变量给进程;清单里写了同名的盖不过它们
    private func environment(_ declared: [String: String]) -> [String: String] {
        let own = builtins.filter { $0.key.hasPrefix("CLAUDE_") }
        return own.merging(declared.mapValues(fill)) { ours, _ in ours }
    }

    private func value(_ name: String) -> String? {
        builtins[name] ?? values[PluginTemplate.configKey(name) ?? name]
    }

    private func fill(_ text: String) -> String {
        PluginTemplate.segments(text).map { segment in
            switch segment {
            case let .literal(literal): literal
            case let .reference(name, defaultText):
                if PluginTemplate.isUnknownForm(name) {
                    "${" + name + (defaultText.map { ":-" + $0 } ?? "") + "}"
                } else {
                    value(name) ?? defaultText ?? ""
                }
            }
        }.joined()
    }

    private func hasUnfilled(_ text: String) -> Bool {
        PluginTemplate.segments(text).contains { segment in
            guard case let .reference(name, defaultText) = segment else { return false }
            return !PluginTemplate.isUnknownForm(name) && value(name) == nil && defaultText == nil
        }
    }
}

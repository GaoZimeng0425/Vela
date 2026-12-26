import CryptoKit
import Foundation

extension PluginManifest {
    /// 用户认可的是「要跑什么」:全部 services 与 mcpServers 代入参数之前的命令、参数、环境变量(远程服务是网址与请求头),
    /// 加上里面引用到的参数默认值(没填时代进去的就是它)。说明、动作、服务的名字与书写顺序都不算,改了不用重新认可
    public var fingerprint: String {
        let defaults = Dictionary(parameters.compactMap { parameter in
            parameter.defaultValue.map { (parameter.key, $0.text) }
        }) { first, _ in first }
        let entries = services.map { Self.entry("service", [$0.command] + $0.arguments, $0.environment, defaults: defaults) }
            + servers.map { server in
                switch server.transport {
                case let .stdio(command, arguments, environment):
                    Self.entry("stdio", [command] + arguments, environment, defaults: defaults)
                case let .http(url, headers): Self.entry("http", [url], headers, defaults: defaults)
                }
            }
        let joined = entries.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 一项写成一行 JSON:文字里的换行与引号转义过,两项拼不出另一种切法
    private static func entry(_ kind: String, _ words: [String], _ variables: [String: String],
                              defaults: [String: String]) -> String {
        var used: [String: String] = [:]
        for case let .reference(name, _) in (words + variables.values).flatMap(PluginTemplate.segments) {
            // 与 PluginResolver 代入时一样认:系统变量先于参数,参数带不带 user_config. 都行
            guard !PluginTemplate.isBuiltin(name) else { continue }
            let key = PluginTemplate.configKey(name) ?? name
            used[key] = defaults[key]
        }
        let object: [Any] = [kind, words, variables, used]
        // 全是文字与文字的字典,写不出 JSON 的情况没有
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

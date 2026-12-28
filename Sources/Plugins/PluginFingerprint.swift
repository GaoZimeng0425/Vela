import CryptoKit
import Foundation

extension PluginManifest {
    /// 用户认可的是「要跑什么」:全部 services 代入参数之前的命令、参数、环境变量,
    /// 加上里面引用到的参数默认值(没填时代进去的就是它)。说明、动作、服务的名字与书写顺序都不算,改了不用重新认可
    public var fingerprint: String {
        let defaults = Dictionary(parameters.compactMap { parameter in
            parameter.defaultValue.map { (parameter.key, $0.text) }
        }) { first, _ in first }
        let entries = services.map { Self.entry([$0.command] + $0.arguments, $0.environment, defaults: defaults) }
        let joined = entries.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 一项写成一行 JSON:文字里的换行与引号转义过,两项拼不出另一种切法
    private static func entry(_ words: [String], _ variables: [String: String], defaults: [String: String]) -> String {
        var used: [String: String] = [:]
        for case let .reference(name, _) in (words + variables.values).flatMap(PluginTemplate.segments) {
            // 参数带不带 user_config. 都认。与系统变量同名的也算:环境里没有那个变量时代进去的是参数默认值
            let key = PluginTemplate.configKey(name) ?? name
            used[key] = defaults[key]
        }
        // 开头这个词进了指纹,改它等于让所有认可过的插件重看一遍
        let object: [Any] = ["service", words, variables, used]
        // 全是文字与文字的字典,写不出 JSON 的情况没有
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

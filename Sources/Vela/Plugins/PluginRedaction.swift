import Foundation
import Plugins

/// 敏感参数的值进提示、摘要、日志之前换成参数名:认密钥的那一层只认得「像密钥」的,
/// 短的、纯数字、像普通词的会原样露出来
enum PluginRedaction {
    /// 再短的不换:会把正常文字换花
    private static let shortest = 4

    /// 这个插件里要换掉的值 → 参数名
    static func values(of plugin: InstalledPlugin, keychain: PluginKeychain = .init()) -> [String: String] {
        var found: [String: String] = [:]
        for parameter in plugin.manifest?.parameters ?? [] where parameter.sensitive {
            let given = [plugin.record?.values[parameter.key], parameter.defaultValue].compactMap(\.?.text)
                + [keychain.values[parameter.key]].compactMap(\.self)
            for value in given where value.count >= shortest && value != ConfigSecrets.mark {
                found[value] = parameter.key
            }
        }
        return found
    }

    /// 按原样换;长的先换,一个值是另一个的一段时不会只换掉一半
    static func naming(_ text: String, _ values: [String: String]) -> String {
        values.sorted { $0.key.count > $1.key.count }.reduce(text) { result, entry in
            result.replacingOccurrences(of: entry.key, with: "(\(entry.value))")
        }
    }
}

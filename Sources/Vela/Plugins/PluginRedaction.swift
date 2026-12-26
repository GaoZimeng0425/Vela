import Foundation
import Plugins

/// 敏感参数的值进提示、摘要、日志之前换成参数名:认密钥的那一层只认得「像密钥」的,
/// 短的、纯数字、像普通词的会原样露出来
enum PluginRedaction {
    /// 再短的不换:会把正常文字换花
    private static let shortest = 4

    /// 这个插件里要换掉的值 → 参数名。钥匙串里的一律算,不看清单现在怎么说;默认值是清单里公开的,不换
    static func values(of plugin: InstalledPlugin, keychain: PluginKeychain = .init()) -> [String: String] {
        let written = (plugin.manifest?.parameters ?? []).filter(\.sensitive).compactMap { parameter in
            plugin.record?.values[parameter.key].map { (parameter.key, $0.text) }
        }
        var found: [String: String] = [:]
        for (key, value) in written + keychain.values.map({ ($0.key, $0.value) }) where value != ConfigSecrets.mark {
            for piece in pieces(of: value) {
                found[piece] = key
            }
        }
        return found
    }

    /// 整个值,加上插件可能单独打印的每一段:多行的一行一段,填了几个的(逗号隔开存)一个一段
    static func pieces(of value: String) -> [String] {
        let parts = value.split { $0.isNewline || $0 == "," }.map { $0.trimmingCharacters(in: .whitespaces) }
        return ([value] + parts.filter { $0 != value }).filter { $0.count >= shortest }
    }

    /// 按原样换;长的先换,一个值是另一个的一段时不会只换掉一半
    static func naming(_ text: String, _ values: [String: String]) -> String {
        values.sorted { $0.key.count > $1.key.count }.reduce(text) { result, entry in
            result.replacingOccurrences(of: entry.key, with: "(\(entry.value))")
        }
    }
}

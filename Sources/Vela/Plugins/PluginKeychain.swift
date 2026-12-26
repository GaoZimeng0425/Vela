import Foundation
import Plugins

/// 一个插件存在钥匙串里的参数:state.json 里写着 ${keychain} 的那几格,取到的真值
struct PluginKeychain: Sendable, Equatable {
    var values: [String: String] = [:]
    /// 钥匙串读不出来(锁着、出错)。和「里面没有」是两回事:没有的只是不在 `values` 里,算缺参数
    var failure: String?

    static func read(_ plugin: InstalledPlugin, from secrets: ConfigSecrets) -> PluginKeychain {
        var found = PluginKeychain()
        for (key, value) in plugin.record?.values ?? [:] where value.text == ConfigSecrets.mark {
            do {
                found.values[key] = try secrets.value(.plugin(plugin.name, parameter: key))
            } catch {
                found.failure = error.localizedDescription
            }
        }
        return found
    }

    /// 记号换成真值;钥匙串里没有的整格拿掉
    func filling(_ recorded: [String: PluginValue]) -> [String: PluginValue] {
        recorded.reduce(into: [:]) { result, entry in
            if entry.value.text != ConfigSecrets.mark {
                result[entry.key] = entry.value
            } else if let value = values[entry.key] {
                result[entry.key] = .string(value)
            }
        }
    }
}

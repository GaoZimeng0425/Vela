import Foundation
import Plugins

/// 一次「保存」要写的东西(纯函数):state.json 里的参数、钥匙串里要存和要删的格
struct PluginSaving: Equatable {
    var values: [String: PluginValue] = [:]
    var stores: [ConfigSecrets.Slot: String] = [:]
    var forgets: Set<ConfigSecrets.Slot> = []

    /// 清单说敏感的,加上现在就存在钥匙串里的(清单后来改口了,值还在那边)
    static func sensitiveKeys(_ manifest: PluginManifest, _ record: PluginRecord) -> Set<String> {
        let stored = record.values.filter { $0.value.text == ConfigSecrets.mark }.keys
        return Set(manifest.parameters.filter(\.sensitive).map(\.key)).union(stored)
    }

    /// 这个插件在钥匙串里可能有的全部格子
    static func slots(of plugin: InstalledPlugin) -> Set<ConfigSecrets.Slot> {
        let declared = plugin.manifest?.parameters.filter(\.sensitive).map(\.key) ?? []
        let marked = plugin.record?.values.filter { $0.value.text == ConfigSecrets.mark }.map(\.key) ?? []
        return Set((declared + marked).map { .plugin(plugin.name, parameter: $0) })
    }

    static func make(_ edit: PluginEdit, plugin name: String, manifest: PluginManifest, record: PluginRecord,
                     keychain: PluginKeychain) -> Result<PluginSaving, PluginControlError> {
        let sensitive = sensitiveKeys(manifest, record)
        if let problem = problem(in: edit, manifest: manifest, sensitive: sensitive) {
            return .failure(PluginControlError(message: problem))
        }
        var saving = PluginSaving(values: edit.values.filter { !$0.value.text.isEmpty })
        // 清单里已经没有、但钥匙串里还有的记号留着:移除插件时靠它删干净
        let declared = Set(manifest.parameters.map(\.key))
        for (key, value) in record.values where !declared.contains(key) && value.text == ConfigSecrets.mark {
            saving.values[key] = value
        }
        for key in sensitive {
            // 记号还在、钥匙串里确实没有了:当没填过,不然缺着参数又没有「清空」可点。读不出来的不算没有
            let lost = keychain.failure == nil && keychain.values[key] == nil
            saving.keep(key, of: name, typed: edit.secrets[key], cleared: edit.cleared.contains(key),
                        old: record.values[key], lost: lost)
        }
        return .success(saving)
    }

    private mutating func keep(_ key: String, of name: String, typed: String?, cleared: Bool,
                               old: PluginValue?, lost: Bool) {
        let slot = ConfigSecrets.Slot.plugin(name, parameter: key)
        if cleared {
            forgets.insert(slot)
            return
        }
        // 手写在 state.json 里的明文,这次搬进钥匙串
        let plain = old.map(\.text).flatMap { $0 == ConfigSecrets.mark || $0.isEmpty ? nil : $0 }
        if let value = typed ?? plain { stores[slot] = value }
        if stores[slot] != nil || (old?.text == ConfigSecrets.mark && !lost) { values[key] = .string(ConfigSecrets.mark) }
    }

    private static func problem(in edit: PluginEdit, manifest: PluginManifest, sensitive: Set<String>) -> String? {
        let parameters = Dictionary(manifest.parameters.map { ($0.key, $0) }) { first, _ in first }
        let typed = edit.secrets.mapValues { PluginValue.string($0) }
        for key in Set(edit.values.keys).union(typed.keys).union(edit.cleared).sorted() {
            guard parameters[key] != nil || sensitive.contains(key) else { return "清单里没有参数「\(key)」" }
        }
        if let key = edit.values.keys.sorted().first(where: sensitive.contains) { return "参数「\(key)」是敏感的,不能按普通参数存" }
        if let key = Set(typed.keys).union(edit.cleared).sorted().first(where: { !sensitive.contains($0) }) {
            return "参数「\(key)」不是敏感参数"
        }
        if let key = edit.secrets.filter({ $0.value.isEmpty || edit.cleared.contains($0.key) }).keys.min() {
            return "参数「\(key)」:新值是空的,或同时又要清空"
        }
        for (key, value) in edit.values.merging(typed, uniquingKeysWith: { first, _ in first }).sorted(by: { $0.key < $1.key }) {
            if value.text == ConfigSecrets.mark { return "参数「\(key)」不能填 \(ConfigSecrets.mark)" }
            guard !value.text.isEmpty, let parameter = parameters[key] else { continue }
            if let problem = parameter.problem(with: value, kind: PluginPlan.fileKind) { return "参数 \(key):\(problem)" }
        }
        return nil
    }
}

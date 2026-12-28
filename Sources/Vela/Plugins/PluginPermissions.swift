import AgentCore
import Plugins

/// 插件动作单独选的权限(ADR-0045 第 6 条):动作对应哪个键、作者建议了什么、作废时说什么
enum PluginPermissions {
    /// 清单与单独选法里的键,和门控从事件里认出来的是同一个
    static func key(plugin: String, action: String) -> String {
        PluginActionRule.key(plugin: plugin, action: action)
    }

    /// 这一档下发它会怎样,写给 list_events;判法与门控一致,这场对话里点过的同意不算在内
    static func asking(plugin: String, action: String, settings: PermissionState.Snapshot?) -> String {
        let (asks, runs) = ("会问用户", "不问,直接发")
        guard let settings else { return asks }
        if settings.mode == .readOnly { return "只读规划档发不了" }
        let key = key(plugin: plugin, action: action)
        switch settings.permission(key) {
        case .ask, .deny: return asks
        case .allow: return runs
        case .follow:
            if PluginActionRule.isHighRisk(action: action) { return asks }
            return settings.mode == .autoApprove || settings.rules.contains(key) ? runs : asks
        }
    }

    /// 没选过时按作者写的算;写 allow 只是建议,照跟随
    static func standing(_ suggested: PluginPermission?) -> ActionPermission {
        switch suggested {
        case .ask: .ask
        case .deny: .deny
        case .follow, .allow, nil: .follow
        }
    }

    static func suggestions(_ plugins: [InstalledPlugin]) -> [String: ActionPermission] {
        let pairs = plugins.flatMap { plugin in
            (plugin.manifest?.services ?? []).flatMap(\.actions).map {
                (key(plugin: plugin.name, action: $0.name), standing($0.suggested))
            }
        }
        return Dictionary(pairs) { first, _ in first }
    }

    /// 作者原来建议每次都问、不允许,新版放宽了、用户又没自己选过的:一个动作一句。
    /// `previous` 是上一次扫到的建议,只在内存里:Vela 没开着的时候换的版本比不出来
    static func loosenedNotices(since previous: [String: ActionPermission], plugins: [InstalledPlugin],
                                chosen: Set<String>) -> [String] {
        plugins.sorted { $0.name < $1.name }.flatMap { plugin in
            (plugin.manifest?.services ?? []).flatMap(\.actions).compactMap { action -> String? in
                let key = key(plugin: plugin.name, action: action.name)
                let now = standing(action.suggested)
                guard !chosen.contains(key), let old = previous[key], old != now, now != .deny else { return nil }
                return "插件「\(plugin.name)」的作者不再建议「\(action.name)」\(old.title),现在\(now.title)"
            }
        }
    }

    /// 定义变了、放宽的选法作废时在对话窗口里说的话,一个插件一句
    static func voidedNotices(_ voided: [String: ActionPermission], plugins: [InstalledPlugin]) -> [String] {
        plugins.sorted { $0.name < $1.name }.compactMap { plugin in
            let prefix = key(plugin: plugin.name, action: "x").dropLast()
            let names = (plugin.manifest?.services ?? []).flatMap(\.actions).map(\.name)
            var kept: [ActionPermission: [String]] = [:]
            var gone: [ActionPermission: [String]] = [:]
            for (key, choice) in voided where key.hasPrefix(prefix) {
                if let action = names.first(where: { self.key(plugin: plugin.name, action: $0) == key }) {
                    kept[choice, default: []].append(action)
                } else {
                    gone[choice, default: []].append(String(key.dropFirst(prefix.count)))
                }
            }
            let clauses = [listed(kept).map { "\($0)不算数了,要的话重新选" },
                           listed(gone).map { "\($0)不算数了(新版里没有这个动作了)" }].compactMap(\.self)
            guard !clauses.isEmpty else { return nil }
            return "插件「\(plugin.name)」变了,\(clauses.joined(separator: ";"))"
        }
    }

    /// 「a、b 的「直接允许」、c 的「跟随权限档」」;一个也没有是 nil
    private static func listed(_ named: [ActionPermission: [String]]) -> String? {
        let parts = ActionPermission.allCases.compactMap { choice in
            named[choice].map { "\($0.sorted().joined(separator: "、")) 的「\(choice.title)」" }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "、")
    }
}

extension ActionPermission {
    /// 设置页选单与提示里的叫法
    var title: String {
        switch self {
        case .follow: "跟随权限档"
        case .ask: "每次都问"
        case .allow: "直接允许"
        case .deny: "不允许"
        }
    }
}

import AgentCore
import Foundation
import Plugins

/// 装着的插件变成设置页看的样子(纯函数,ADR-0045 第 9 条)
enum PluginOverview {
    /// 只有接线知道的那部分
    struct Live {
        var state: PluginState?
        var keychain = PluginKeychain()
        var agents: [String] = []
        /// 没套上沙箱、动作太长没给 agent 这类
        var notes: [String] = []
        /// 敏感参数值换成参数名、抹过密钥
        var redact: (String) -> String = { $0 }
        /// 用户给动作单独选的:清单与另存的那几种
        var permissions = PermissionState.Stored()
    }

    /// 仓库在前面的那个插件决定顺序(插件按名字扫)
    static func repositories(_ installed: [InstalledPlugin], info: (InstalledPlugin) -> PluginInfo) -> [PluginRepositoryInfo] {
        var groups: [(repository: PluginRepository, members: [InstalledPlugin])] = []
        for plugin in installed {
            // state.json 读不出的不知道从哪来:单独成一组,让人看得见
            let repository = plugin.record?.source.repository
                ?? .folder(plugin.dataDirectory.deletingLastPathComponent().path)
            if let index = groups.firstIndex(where: { $0.repository.isSame(as: repository) }) {
                groups[index].members.append(plugin)
            } else {
                groups.append((repository, [plugin]))
            }
        }
        return groups.map { group in
            let commit: String? = if case .github(let source)? = group.members.first?.record?.source { source.commit } else { nil }
            let (id, title): (PluginRepositoryID, String) = switch group.repository {
            case .github(let repo): (.github(repo), repo)
            case .folder(let path): (.folder(path), URL(fileURLWithPath: path).lastPathComponent)
            }
            return PluginRepositoryInfo(id: id, title: title, commit: commit, plugins: group.members.map(info))
        }
    }

    static func info(_ plugin: InstalledPlugin, _ live: Live) -> PluginInfo {
        let manifest = plugin.manifest
        let record = plugin.record
        let sensitive = (manifest.flatMap { manifest in record.map { PluginSaving.sensitiveKeys(manifest, $0) } } ?? [])
            .union(live.keychain.values.keys)
        // 只给清单里声明了、又不敏感的:state.json 里别的东西可能是手写的密钥;多给了设置页原样交回来也存不了
        let declared = manifest?.parameters ?? []
        let open = Set(declared.map(\.key)).subtracting(sensitive)
        let values = (record?.values ?? [:]).filter { open.contains($0.key) && $0.value.text != ConfigSecrets.mark }
        let stored = sensitive.filter { key in
            let text = record?.values[key]?.text ?? ""
            return text == ConfigSecrets.mark ? live.keychain.values[key] != nil : !text.isEmpty
        }
        let notes = (manifest.map { reminders($0, sensitive: sensitive) + PluginPlan.partial($0) } ?? []) + live.notes
        var info = PluginInfo(
            id: plugin.name, title: AuthoredText.oneLine(record?.title ?? manifest?.title ?? plugin.name),
            version: manifest?.version.map(AuthoredText.oneLine), summary: AuthoredText.oneLine(manifest?.summary ?? ""),
            enabled: record?.enabled ?? false, state: state(plugin, live),
            problem: problem(plugin).map(live.redact),
            isUsable: !plugin.nothingUsable && manifest?.services.isEmpty != true, review: review(plugin), fingerprint: manifest?.fingerprint,
            commands: manifest.map { manifest in manifest.services.map(manifest.shownCommand) } ?? [],
            actions: manifest?.services.flatMap(\.actions).map { action($0, of: plugin.name, live) } ?? [],
            parameters: declared.map { sensitive.contains($0.key) ? $0.markedSensitive() : $0 }, values: values, stored: stored,
            reportInstruction: record?.reportInstruction, agents: live.agents, notes: notes.map(live.redact))
        info.definition = ConsentDefinitions.fingerprint(of: plugin)
        return info
    }

    private static func action(_ action: PluginAction, of plugin: String, _ live: Live) -> PluginActionInfo {
        let key = PluginPermissions.key(plugin: plugin, action: action.name)
        let chosen = live.permissions.rules.contains(key) ? .allow : live.permissions.choices[key]
        return PluginActionInfo(
            name: action.name, summary: AuthoredText.oneLine(action.summary), suggested: action.suggested,
            permission: chosen ?? PluginPermissions.standing(action.suggested),
            highRisk: MCPToolRule.isHighRisk(toolName: PluginPermissions.toolName(plugin: plugin, action: action.name)))
    }

    /// 会自己再去下载程序来跑的命令
    private static let downloaders: Set<String> = ["npx", "bunx", "uvx", "bun", "npm", "pip"]

    /// 打开之前要提醒的:光看命令看不出来的事
    private static func reminders(_ manifest: PluginManifest, sensitive: Set<String>) -> [String] {
        var found: [String] = []
        if manifest.services.contains(where: { downloaders.contains(($0.command as NSString).lastPathComponent) }) {
            found.append("启动时会另外从网上下载程序,那部分不在你看到的命令里")
        }
        if manifest.services.contains(where: { !$0.commandReferences.isDisjoint(with: sensitive) }) {
            found.append("密钥会出现在命令行里,这台 Mac 上别的程序看得到")
        }
        return found
    }

    /// 开不了的原因:清单读不出这类,或里面没有这一版接得了的东西
    static func problem(_ plugin: InstalledPlugin) -> String? {
        plugin.problem ?? (plugin.manifest?.services.isEmpty == true ? PluginPlan.nothingToRun : nil)
    }

    static func review(_ plugin: InstalledPlugin) -> PluginReview? {
        guard problem(plugin) == nil, let record = plugin.record, let manifest = plugin.manifest else { return nil }
        guard let approved = record.approved else { return record.enabled ? nil : .firstOpen }
        return approved == manifest.fingerprint ? nil : .commandsChanged
    }

    private static func state(_ plugin: InstalledPlugin, _ live: Live) -> PluginState {
        let failed = { (reason: String) in PluginState.failed(PluginFailure(reason: live.redact(reason), retryAt: nil, attempt: 0)) }
        guard plugin.record?.enabled == true else {
            // 开不了的不催着填参数
            let missing = problem(plugin) == nil ? PluginPlan.missing(plugin, keychain: live.keychain) : []
            return missing.isEmpty ? .off : .needsConfig(missing: missing)
        }
        switch PluginPlan.make(plugin, system: [:], keychain: live.keychain).verdict {
        case .off: return .off
        case .blocked(let reason): return failed(reason)
        case .needsConfig(let missing): return .needsConfig(missing: missing)
        case .ready:
            guard case .failed(let failure)? = live.state else { return live.state ?? .off }
            return .failed(PluginFailure(reason: live.redact(failure.reason), retryAt: failure.retryAt, attempt: failure.attempt))
        }
    }
}

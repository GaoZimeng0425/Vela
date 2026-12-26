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
        let sensitive = manifest.flatMap { manifest in record.map { PluginSaving.sensitiveKeys(manifest, $0) } } ?? []
        let values = (record?.values ?? [:]).filter { !sensitive.contains($0.key) && $0.value.text != ConfigSecrets.mark }
        let stored = sensitive.filter { key in
            let text = record?.values[key]?.text ?? ""
            return text == ConfigSecrets.mark ? live.keychain.values[key] != nil : !text.isEmpty
        }
        let notes = (manifest.map(PluginPlan.notes) ?? []) + live.notes
        return PluginInfo(
            id: plugin.name, title: record?.title ?? manifest?.title ?? plugin.name, version: manifest?.version,
            summary: manifest?.summary ?? "", enabled: record?.enabled ?? false, state: state(plugin, live),
            problem: problem(plugin).map(live.redact),
            isUsable: !plugin.nothingUsable && manifest?.services.isEmpty != true, review: review(plugin), fingerprint: manifest?.fingerprint,
            commands: manifest?.services.map { live.redact(command($0)) } ?? [],
            actions: manifest?.services.flatMap(\.actions).map {
                PluginActionInfo(name: $0.name, summary: $0.summary, suggested: $0.suggested)
            } ?? [],
            parameters: manifest?.parameters ?? [], values: values, stored: stored,
            reportInstruction: record?.reportInstruction, agents: live.agents, notes: notes.map(live.redact))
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

    /// 认可的是命令连同环境变量,给人看的也要带上;看不见的控制字符换掉
    private static func command(_ spec: PluginProcessSpec) -> String {
        let variables = spec.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value) " }.joined()
        let shown = variables.unicodeScalars.map { scalar -> Character in
            [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
                ? " " : Character(scalar)
        }
        return String(shown) + spec.commandLine
    }
}

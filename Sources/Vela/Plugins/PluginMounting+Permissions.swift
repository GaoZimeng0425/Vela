import AgentCore
import Plugins

/// 动作权限那一头的接线(ADR-0045 第 6 条)
extension PluginMounting {
    /// 权限在别处改了(审批卡、「始终允许」页),开着的「插件」页跟着刷新;权限档页上不显示。
    /// 收到的一方只读不写,绕不成圈。接线与应用同生死,不退订;弱引用,不替谁续命
    static func followPermissions(_ permissions: PermissionState?, changes: PluginChanges) {
        permissions?.onChange { [weak changes] change in
            if case .mode = change { return }
            changes?.send()
        }
    }

    /// 这几个插件此刻能发的动作:开着、起得来、没停下、用户没选不允许。拿的那一刻现算,改选法不用重扫、不重启进程
    nonisolated func offered(to plugins: [String]) -> @Sendable () -> [PluginActionEntry] {
        let (shared, permissions) = (shared, parts.permissions)
        return {
            let entries = shared.board.withLock { board in
                // 不再自动重试的失败算停下了,清单里也这么写
                plugins.filter { name in
                    guard case .failed(let failure)? = board.services[name]?.state else { return true }
                    return failure.retryAt != nil
                }.flatMap { board.actions[$0] ?? [] }
            }
            guard let settings = permissions?.snapshot() else { return entries }
            return entries.filter {
                settings.permission(PluginPermissions.key(plugin: $0.process.plugin, action: $0.action.name)) != .deny
            }
        }
    }

    /// 对一遍同意:交进作者建议;命令、动作、来源变了的,没了的,撤掉放宽的(开关、重启、参数值不算),
    /// 作废的、作者不再建议收紧的各说一声。只在重扫里做。回撤掉的前缀
    func consent(_ installed: [InstalledPlugin]) -> Set<String> {
        guard let permissions = parts.permissions else { return [] }
        let had = permissions.persisted
        let previous = permissions.suggest(PluginPermissions.suggestions(installed))
        let done = ConsentDefinitions.reconcile(plugins: installed, in: permissions)
        let notices = PluginPermissions.voidedNotices(done.voided, plugins: installed)
            + PluginPermissions.loosenedNotices(since: previous, plugins: installed,
                                                chosen: had.rules.union(had.choices.keys))
        notices.forEach { parts.notice(parts.redact($0)) }
        return done.changed
    }
}

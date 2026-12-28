import AgentCore
import Plugins
import Session

extension PluginMounting {
    /// 这个 agent 此刻该看到的插件清单;头一遍还没扫完为 nil。步边界上叫:只读内存,不读盘、不读钥匙串、不排队
    nonisolated func roster(for profile: AgentProfile, among profiles: [AgentProfile]) -> PluginRosterNote? {
        let (entries, services) = shared.board.withLock { ($0.roster, $0.services) }
        guard let entries else { return nil }
        let sends = canSend(profile)
        let live = entries.map { entry in
            var entry = entry
            // 不再自动重试的失败;还会重试的仍旧算开着
            if entry.status == .on, case .failed(let failure)? = services[entry.name]?.state, failure.retryAt == nil {
                entry.status = .stopped
            }
            // 只给挂给它、它又发得出的列动作;认的与 send_event 是同一个函数
            if sends, entry.status == .on, profile.plugins.contains(entry.name) {
                entry.actions = offered(to: [entry.name])().map {
                    PluginRoster.Action(name: $0.action.name, summary: parts.redact($0.summary))
                }
            }
            return entry
        }
        return PluginRoster.render(live, for: profile, among: profiles)
    }

    /// 它的工具目录里有没有 send_event:就照目录那一份看(挂的插件装没装、工具名单)
    private nonisolated func canSend(_ profile: AgentProfile) -> Bool {
        tools(for: profile, local: CombinedTools([]), caller: .main, handle: { nil }).specs
            .contains { $0.name == EventTools.send }
    }

    /// 重扫时算好:清单要的东西都在这时的盘上与钥匙串里
    static func rosterEntries(_ installed: [InstalledPlugin], plans: [String: PluginPlan],
                              keychain: [String: PluginKeychain],
                              redact: (String) -> String) -> [PluginRoster.Entry] {
        installed.compactMap { plugin in
            let info = PluginOverview.info(plugin, .init(keychain: keychain[plugin.name] ?? .init()))
            var entry = PluginRoster.entry(info, verdict: plans[plugin.name]?.verdict ?? .off)
            // 落盘时像密钥的会被抹掉;内存里不先抹,重启后比全文不等,会多给一份
            if let summary = entry?.summary { entry?.summary = redact(summary) }
            return entry
        }
    }
}

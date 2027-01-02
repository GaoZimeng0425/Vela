import AgentCore
import Foundation
import Plugins
import Session

/// 「给谁用」:agent 配置文件里的 `plugins`,写了工具名单的一并放行发事件、查事件两个工具(设计 f.4)
struct PluginAgents: Sendable {
    let store: AgentConfigStore

    /// 主 Agent 在前,其余按名字;外部 agent 用不上 Vela 的插件
    func profiles() -> [AgentProfile] {
        let loaded = store.readAgents()
        return [loaded.main] + loaded.profiles.filter { $0.external == nil }
    }

    static func using(_ plugin: String, in profiles: [AgentProfile]) -> [String] {
        profiles.filter { $0.plugins.contains(plugin) }.map(\.id)
    }

    /// 让且只让 `wanted` 这几个能用。先把要写的都备齐(有读不出的文件就一个也不写),再逐个写。
    /// 写成过一份就把 `changed` 置上:半路失败时,写成的那几份也要重新加载
    func assign(_ plugin: String, to wanted: Set<String>, changed: inout Bool) throws(PluginControlError) {
        let profiles = profiles()
        if let unknown = wanted.subtracting(profiles.map(\.id)).min() {
            throw PluginControlError(message: "没有叫「\(unknown)」的 agent")
        }
        var drafts: [(id: String, draft: AgentProfileFile.Draft)] = []
        for profile in profiles where profile.plugins.contains(plugin) != wanted.contains(profile.id) {
            try drafts.append((profile.id, draft(of: profile, plugin: plugin, adding: wanted.contains(profile.id))))
        }
        for (id, draft) in drafts {
            do {
                try store.saveAgent(id: id, draft: draft)
                changed = true
            } catch {
                throw PluginControlError(message: "\(id).json 没写成:\(error.texts.joined(separator: ";"))")
            }
        }
    }

    /// 主 Agent 的文件只记与代码里不同的;别的身份写完整定义(ADR-0064)
    private func draft(of profile: AgentProfile, plugin: String,
                       adding: Bool) throws(PluginControlError) -> AgentProfileFile.Draft {
        let onFile = try written(profile.id)
        let builtin = profile.id == AgentProfile.mainID ? AgentProfile.main : nil
        var draft = builtin == nil ? AgentProfileFile.Draft(complete: profile) : onFile
        let plugins = profile.plugins.filter { $0 != plugin } + (adding ? [plugin] : [])
        draft.plugins = plugins == (builtin?.plugins ?? []) ? nil : plugins
        if let names = profile.toolNames {
            // 一个插件都不挂了才收走那两个
            let changed = adding ? names.union(EventTools.all) : plugins.isEmpty ? names.subtracting(EventTools.all) : names
            draft.tools = changed == builtin?.toolNames ? nil : .only(changed)
        }
        return draft
    }

    /// 文件里现在写的;没有文件是空白的一份
    private func written(_ id: String) throws(PluginControlError) -> AgentProfileFile.Draft {
        let file = store.agentFileURL(id: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return AgentProfileFile.Draft() }
        guard let data = try? Data(contentsOf: file), case .success(let draft) = AgentProfileFile.parse(data) else {
            throw PluginControlError(message: "\(id).json 读不出,先在「Agent 配置」里改好")
        }
        return draft
    }
}

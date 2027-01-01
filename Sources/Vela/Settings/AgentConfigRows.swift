import AgentCore
import MCPServer
import Session
import StatusSurface
import SwiftUI

/// 清单里一个 agent 那一行:名字、是哪一种(主 Agent / 干活 Agent,内建的 / 改过内建的 / 自定义)、说明与它挂了什么
struct AgentRow: View {
    let profile: AgentProfile
    /// `~/.vela/agents` 里有它的配置文件(自定义的,或改过内建的);内建的没有文件,就没有东西可删
    let hasFile: Bool
    let open: () -> Void
    let edit: () -> Void
    let remove: () -> Void

    private static let builtinIDs = Set(AgentProfile.builtinWorkers.map(\.id)).union([AgentProfile.mainID])

    var body: some View {
        SettingsRow(title: profile.id, detail: kind, note: Self.note(profile), edit: edit, remove: hasFile ? remove : nil) {
            if hasFile { Button("打开文件", action: open).controlSize(.small) }
        }
    }

    private var kind: String {
        let role = profile.id == AgentProfile.mainID ? "主 Agent" : "干活 Agent"
        guard hasFile else { return "\(role) · 内建" }
        return Self.builtinIDs.contains(profile.id) ? "\(role) · 改过内建的" : "\(role) · 自定义"
    }

    private static func note(_ profile: AgentProfile) -> String {
        if let external = profile.external {
            return profile.summary + "\n外部 agent,用它自己的模型、工具与设置 · 启动命令:" + ([external.command] + external.arguments).joined(separator: " ")
        }
        let tools: String
        if let listed = profile.toolNames {
            tools = listed.isEmpty ? "无" : listed.sorted().joined(separator: "、")
        } else {
            tools = profile.id == AgentProfile.mainID ? "自己的几个(派活、翻记录、改长期记忆等)和全部执行工具" : "全部执行工具"
        }
        return profile.summary + "\n工具:" + tools + " · skill:" + list(profile.skillNames) + " · MCP:" + list(profile.mcpServers)
    }

    private static func list(_ names: [String]) -> String { names.isEmpty ? "无" : names.joined(separator: "、") }
}

/// 清单里一个 skill 那一行:名字、文件在哪、一句说明
struct SkillRow: View {
    let skill: Skill
    let open: () -> Void
    let show: () -> Void
    let remove: () -> Void

    var body: some View {
        SettingsRow(title: skill.name, detail: Self.location(skill), note: skill.description, edit: nil, remove: remove) {
            Button("打开", action: open).controlSize(.small).help("用默认的应用打开这份文档")
            Button("Finder 里显示", action: show).controlSize(.small)
        }
    }

    /// 放在目录里的写 `<name>/SKILL.md`,否则就是文件名
    private static func location(_ skill: Skill) -> String {
        let inFolder = skill.file.lastPathComponent == SkillLibrary.openStandardFile
            && skill.file.deletingLastPathComponent().lastPathComponent == skill.name
        return inFolder ? "\(skill.name)/\(SkillLibrary.openStandardFile)" : skill.file.lastPathComponent
    }
}

/// 清单里一个 MCP server 那一行:名字、本地命令或远程地址、环境变量与请求头的名字(值不显示);要网页登录的,加登录状态与按钮
struct MCPServerRow: View {
    let server: MCPServerConfig
    @ObservedObject var logins: MCPLoginModel
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            SettingsRow(title: server.name, detail: Self.detail(server), note: Self.note(server), edit: edit, remove: remove) { login }
            if let failure = logins.failure, failure.server == server.name {
                // 自己取消的、本来就不用登录的不算出错
                if [.cancelled, .notAsked].contains(failure.error) {
                    Caption(failure.error.localizedDescription)
                } else {
                    Warning(failure.error.localizedDescription)
                }
            }
        }
    }

    @ViewBuilder private var login: some View {
        if logins.loggingIn == server.name {
            status("在浏览器里授权…")
            Button("取消") { logins.cancel() }.controlSize(.small)
        } else {
            switch logins.states[server.name] {
            case .loggedIn:
                status("已登录")
                Button("退出登录") { Task { await logins.logOut(server.name) } }.controlSize(.small)
            case .loggedOut:
                status("未登录")
                logInButton
            // 还没连过,不知道要不要登录:按钮给着,不说「未登录」
            case .unknown: logInButton
            case .notNeeded, nil: EmptyView()
            }
        }
    }

    private var logInButton: some View {
        Button("登录") { logins.logIn(server.name) }.controlSize(.small).disabled(logins.loggingIn != nil)
    }

    private func status(_ text: String) -> some View {
        Text(text).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText).fixedSize()
    }

    private static func detail(_ server: MCPServerConfig) -> String {
        switch server.transport {
        case .stdio(let command, let args, _): "本地 · " + ([command] + args).joined(separator: " ")
        case .http(let url, _): "远程 · " + url.absoluteString
        }
    }

    private static func note(_ server: MCPServerConfig) -> String {
        var notes: [String] = []
        switch server.transport {
        case .stdio(_, _, let env):
            if !env.isEmpty { notes.append("环境变量 " + env.keys.sorted().joined(separator: "、")) }
        case .http(_, let headers):
            if !headers.isEmpty { notes.append("请求头 " + headers.keys.sorted().joined(separator: "、")) }
        }
        if server.startupSeconds != MCPServerConfig.defaultStartupSeconds { notes.append("启动最多等 \(server.startupSeconds) 秒") }
        return notes.joined(separator: " · ")
    }
}

/// 清单里一条钩子规则那一行:调哪个 server 的哪个工具(或跑哪条命令)、挂在哪个时刻、带不带参数
struct HookRuleRow: View {
    let rule: HookRule
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        SettingsRow(title: Self.title(rule), detail: HookEventLabel.menuTitle(rule.event),
                    note: Self.note(rule), edit: edit, remove: remove)
    }

    /// 跑命令的那条标题就是命令本身
    private static func title(_ rule: HookRule) -> String {
        switch rule.action {
        case .mcpTool(let server, let tool, _): "\(server)/\(tool)"
        case .command(let command): command
        }
    }

    private static func note(_ rule: HookRule) -> String {
        var notes: [String] = []
        if rule.input != nil { notes.append("传参数") }
        if rule.timeout != HookWire.defaultTimeout {
            notes.append("最多等 " + HookRuleDraft.text(rule.timeoutSeconds) + " 秒")
        }
        if rule.blockOnFailure { notes.append("失败时拦下") }
        return notes.joined(separator: " · ")
    }
}

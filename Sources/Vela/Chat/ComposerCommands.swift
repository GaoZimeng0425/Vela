import AppKit
import Foundation
import Session
import SwiftUI

/// 输入框 `/` 弹窗里的命令。执行在 ComposerMenuModel(经 ComposerCommandActions 接到各处)
enum ComposerCommand: Equatable, Sendable {
    case new, stop, compact, settings, permission, model
    /// 思考强度的一档(low / high / max)
    case effort(String)
    case mcp, skills, tasks, pin, reload
    /// 切回一段旧对话(ADR-0032):`id` 是那本旧账最新一段的会话 id,`label` 是最后用过的时刻,`summary` 是第一句与条数。
    /// `id` 为 nil 是说明行(还在读、或没有旧对话),选中什么也不做
    case resume(id: String?, label: String, summary: String)

    /// 不带 `/` 的名字:拿来过滤,也拼出行上显示的 `/名字`
    var name: String {
        switch self {
        case .new: "new"
        case .stop: "stop"
        case .compact: "compact"
        case .settings: "settings"
        case .permission: "permission"
        case .model: "model"
        case .effort(let level): "effort \(level)"
        case .mcp: "mcp"
        case .skills: "skills"
        case .tasks: "tasks"
        case .pin: "pin"
        case .reload: "reload"
        case .resume(let id, let label, _): id == nil ? "resume" : "resume \(label)"
        }
    }

    var detail: String {
        switch self {
        case .new: "重新开始对话:这本账归档,另起一本"
        case .stop: "停止这一轮(同 Esc)"
        case .compact: "压缩上下文"
        case .settings: "打开设置"
        case .permission: "切换权限档"
        case .model: "打开设置的「模型」页"
        case .effort(let level): "思考强度设为\(ComposerCommands.effortLabel(level))"
        case .mcp: "打开 ~/.vela/mcp.json"
        case .skills: "在 Finder 里打开 ~/.vela/skills"
        case .tasks: "打开或关上任务面板"
        case .pin: "对话窗口置顶 / 取消置顶"
        case .reload: "重新加载 skill、MCP、Agent 配置"
        case .resume(_, _, let summary): summary
        }
    }
}

/// 命令表与默认的几个文件动作
enum ComposerCommands {
    static func effortLabel(_ level: String) -> String {
        switch level {
        case "low": "低"
        case "high": "高"
        case "max": "最大"
        default: level
        }
    }

    /// 弹窗里的命令候选,按表的次序。`compactAvailable`、`reloadAvailable`、`permissionAvailable` 为假时
    /// 不列 /compact、/reload、/permission(还没接线);`currentEffort` 那一档标为当前
    static func suggestions(currentEffort: String, compactAvailable: Bool, reloadAvailable: Bool = false,
                            permissionAvailable: Bool = true) -> [ComposerSuggestion] {
        var commands: [ComposerCommand] = [.new, .stop]
        if compactAvailable { commands.append(.compact) }
        commands.append(.settings)
        if permissionAvailable { commands.append(.permission) }
        commands.append(.model)
        commands += ModelPreferences.effortLevels.map { .effort($0) }
        commands += [.mcp, .skills, .tasks, .pin]
        if reloadAvailable { commands.append(.reload) }
        return commands.map { command in
            var item = ComposerSuggestion(action: .command(command), title: "/" + command.name,
                                          detail: command.detail, matchName: command.name)
            if case .effort(let level) = command { item.isCurrent = level == currentEffort }
            return item
        }
    }

    /// 旧对话 → /resume 的几条(最近的在前,同传进来的次序)。nil = 还在后台读;一条都没有给一行说明
    static func resumeSuggestions(_ list: [ResumableConversation]?) -> [ComposerSuggestion] {
        guard let list, !list.isEmpty else {
            let hint = list == nil ? loadingResumesHint : noResumesHint
            return [suggestion(.resume(id: nil, label: "", summary: hint))]
        }
        return list.map { conversation in
            let first = conversation.firstSaid.map { String($0.prefix(30)) } ?? "(没有用户的话)"
            return suggestion(.resume(id: conversation.id, label: MainAgentRunner.resumeTime(conversation.lastAt),
                                      summary: "\(first) · \(conversation.messageCount) 条"))
        }
    }

    static let loadingResumesHint = "正在读取旧对话…"
    static let noResumesHint = "还没有「重新开始」归档的旧对话"

    private static func suggestion(_ command: ComposerCommand) -> ComposerSuggestion {
        ComposerSuggestion(action: .command(command), title: "/" + command.name, detail: command.detail, matchName: command.name)
    }

    /// skill 库 → 弹窗的 skill 候选。读不出的文件不列(只用读出来的那些)
    static func skillSuggestions(_ loaded: SkillLibrary.Loaded) -> [ComposerSuggestion] {
        loaded.skills.map { ComposerSuggestion(action: .skill($0.name), title: "$" + $0.name, detail: $0.description, matchName: $0.name) }
    }

    /// 一个 skill 都没有时 Skills 组里的提示
    static let noSkillsHint = "~/.vela/skills 里还没有 skill"
    /// 第一次弹出、skill 库还在后台读时 Skills 组里的提示
    static let loadingSkillsHint = "正在读取 skill…"

    /// /mcp:用默认程序打开 mcp.json;文件还没有就在 Finder 里打开它所在的目录
    @MainActor
    static func openMCPConfig(_ file: URL = VelaHome.url("mcp.json"), fileManager: FileManager = .default) {
        NSWorkspace.shared.open(fileManager.fileExists(atPath: file.path) ? file : file.deletingLastPathComponent())
    }

    /// /skills:在 Finder 里打开 skill 目录(还没有就先建)
    @MainActor
    static func openSkillsFolder(_ directory: URL = VelaHome.url("skills"), fileManager: FileManager = .default) {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}

/// 组装根这一侧:命令弹窗要用到的应用动作。AppEnvironment 实现它;单测里用假的走同一个工厂
@MainActor
protocol ComposerCommandTarget: AnyObject {
    func startOverAgent()
    func interruptAll()
    func toggleTaskPanel()
    func compactConversation() async
    func reloadConfiguration() async -> String
    func addChatNotice(_ text: String)
    func openSettings(at page: SettingsPage?)
    /// /resume 的候选:能切回的旧对话(后台读盘)
    func resumableConversations() async -> [ResumableConversation]
    /// /resume 选中一条:切回那段旧对话
    func resumeConversation(_ id: String) async
}

extension ComposerCommandActions {
    /// 对话窗口接线:重新开始、停止与菜单、Esc 同一路;任务面板同菜单的开关;/compact、/reload 接主 Agent 与配置重载,
    /// /reload 的摘要作为对话列表里的提示行(与「已重新开始」同一处)
    @MainActor
    static func wired(to target: some ComposerCommandTarget) -> ComposerCommandActions {
        ComposerCommandActions(
            startOver: { [weak target] in target?.startOverAgent() },
            stop: { [weak target] in target?.interruptAll() },
            compact: { [weak target] in Task { @MainActor in await target?.compactConversation() } },
            toggleTaskPanel: { [weak target] in target?.toggleTaskPanel() },
            reload: { [weak target] in await target?.reloadConfiguration() ?? "" },
            showNotice: { [weak target] text in target?.addChatNotice(text) },
            openSettings: { [weak target] page in target?.openSettings(at: page) },
            listResumable: { [weak target] in await target?.resumableConversations() ?? [] },
            resume: { [weak target] id in Task { @MainActor in await target?.resumeConversation(id) } })
    }
}

/// 放在这里不放 AppEnvironment.swift:那边快到行数上限
extension AppEnvironment: ComposerCommandTarget {
    var composerCommands: ComposerCommandActions { .wired(to: self) }

    func toggleTaskPanel() {
        taskPanel.settings.setOpen(!taskPanel.settings.isOpen)
    }

    /// /compact:主 Agent 的账手动压一次(AgentCommands.compact,在跑时提示先停止)
    func compactConversation() async {
        await commands.compact()
    }

    func addChatNotice(_ text: String) {
        chatFeed.addNotice(text)
    }

    /// /resume:能切回的旧对话(主 Agent 那边后台读盘)
    func resumableConversations() async -> [ResumableConversation] {
        await commands.resumableConversations()
    }

    /// /resume 选中一条:切回(AgentCommands.resume,在跑时提示先停止)
    func resumeConversation(_ id: String) async {
        await commands.resume(id)
    }

    /// 设置窗口是 SwiftUI 的 Window 场景,只有场景里拿得到 openWindow:菜单栏那边登记进来(SettingsOpener)
    func openSettings(at page: SettingsPage?) {
        AppEnvironment.settingsOpener.open(at: page)
    }
}

/// 从 AppKit 那侧(对话窗口)打开设置窗口:设置是 SwiftUI 的 Window 场景,openWindow 只在场景里的视图拿得到,
/// 菜单栏的图标与菜单一出现就把它登记到这里(`registersSettingsOpener()`)。还没登记时什么都不做
@MainActor
final class SettingsOpener {
    private var openWindow: OpenWindowAction?

    func register(_ openWindow: OpenWindowAction) {
        self.openWindow = openWindow
    }

    func open(at page: SettingsPage?) {
        guard let openWindow else {
            DebugLog.write("对话窗口要打开设置,但菜单栏场景还没登记 openWindow:这次没打开")
            return
        }
        SettingsWindow.open(openWindow, at: page)
    }
}

extension AppEnvironment {
    /// 存在静态属性上:AppEnvironment 本身就是全应用一份,它的文件已到行数上限
    static let settingsOpener = SettingsOpener()
}

/// 把所在场景的 openWindow 登记给 `AppEnvironment.settingsOpener`
private struct SettingsOpenerRegistration: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear { AppEnvironment.settingsOpener.register(openWindow) }
    }
}

extension View {
    func registersSettingsOpener() -> some View {
        modifier(SettingsOpenerRegistration())
    }
}

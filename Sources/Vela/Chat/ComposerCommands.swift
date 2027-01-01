import AppKit
import Foundation
import Session
import SwiftUI

/// 输入框 `/` 弹窗里的命令。执行在 ComposerMenuModel(经 ComposerCommandActions 接到各处)
enum ComposerCommand: Equatable, Sendable {
    case new, stop, compact, dream, settings, permission, model
    /// 思考强度的一档(low / high / max)
    case effort(String)
    case mcp, skills, tasks, memory, pin, reload
    /// 切回一段旧对话(ADR-0032):选中后弹窗原地换成旧对话列表,再选一段
    case resume

    /// 不带 `/` 的名字:拿来过滤,也拼出行上显示的 `/名字`
    var name: String {
        switch self {
        case .new: "new"
        case .stop: "stop"
        case .compact: "compact"
        case .dream: "dream"
        case .settings: "settings"
        case .permission: "permission"
        case .model: "model"
        case .effort(let level): "effort \(level)"
        case .mcp: "mcp"
        case .skills: "skills"
        case .tasks: "tasks"
        case .memory: "memory"
        case .pin: "pin"
        case .reload: "reload"
        case .resume: "resume"
        }
    }

    var detail: String {
        switch self {
        case .new: "重新开始对话:当前这场归档,另起一场"
        case .stop: "停止这一轮(同 Esc)"
        case .compact: "压缩上下文"
        case .dream: "马上整理一次记忆(平时每晚自动做)"
        case .settings: "打开设置"
        case .permission: "切换权限档"
        case .model: "打开设置的「模型」页"
        case .effort(let level): "思考强度设为\(ComposerCommands.effortLabel(level))"
        case .mcp: "打开 ~/.vela/mcp.json"
        case .skills: "在 Finder 里打开 ~/.vela/skills"
        case .tasks: "打开或关上任务面板"
        case .memory: "看记忆:长期记忆、主题页、每天的小结"
        case .pin: "对话窗口置顶 / 取消置顶"
        case .reload: "重新加载 skill、MCP、Agent 配置"
        case .resume: "切回一段旧对话"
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
                            permissionAvailable: Bool = true, resumeAvailable: Bool = false,
                            dreamAvailable: Bool = false) -> [ComposerSuggestion] {
        var commands: [ComposerCommand] = [.new]
        if resumeAvailable { commands.append(.resume) } // 紧跟 /new(重新开始与切回是一对)
        commands.append(.stop)
        if compactAvailable { commands.append(.compact) }
        if dreamAvailable { commands.append(.dream) }
        commands.append(.settings)
        if permissionAvailable { commands.append(.permission) }
        commands.append(.model)
        commands += ModelPreferences.effortLevels.map { .effort($0) }
        commands += [.mcp, .skills, .tasks, .memory, .pin]
        if reloadAvailable { commands.append(.reload) }
        return commands.map { command in
            var item = ComposerSuggestion(action: .command(command), title: "/" + command.name,
                                          detail: command.detail, matchName: command.name)
            if case .effort(let level) = command { item.isCurrent = level == currentEffort }
            return item
        }
    }

    /// 旧对话 → 选中 /resume 后列表里的各行(最近的在前,同传进来的次序):第一句原话(只取第一行)作名称,
    /// 最后用过的时刻与条数作说明;按第一句过滤
    static func conversationRows(_ list: [ResumableConversation]) -> [ComposerSuggestion] {
        list.map { conversation in
            let first = conversation.firstSaid?.split(whereSeparator: \.isNewline).first.map(String.init)
            return ComposerSuggestion(action: .conversation(conversation.id), title: first ?? "(没有用户的话)",
                                      detail: "\(MainAgentRunner.resumeTime(conversation.lastAt)) · \(conversation.messageCount) 条",
                                      matchName: conversation.firstSaid ?? "")
        }
    }

    static let loadingResumesHint = "正在读取旧对话…"
    static let noResumesHint = "还没有归档的旧对话"
    /// 旧对话列表里打的字一段都对不上
    static let noMatchingResumesHint = "没有对得上的旧对话"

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
    func showMemory()
    func compactConversation() async
    func dreamNow()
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
            dream: { [weak target] in target?.dreamNow() },
            toggleTaskPanel: { [weak target] in target?.toggleTaskPanel() },
            showMemory: { [weak target] in target?.showMemory() },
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

    /// /memory:打开面板的「记忆」那一格
    func showMemory() {
        todoPanel.show(.memory)
    }

    /// /compact:主 Agent 的账手动压一次(AgentCommands.compact,在跑时提示先停止)
    func compactConversation() async {
        await commands.compact()
    }

    /// /dream:马上整理一次记忆(ADR-0068)
    func dreamNow() {
        Task { await dreamer.run(asked: true) }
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

/// 打开设置窗口:对话窗口的 /settings、/model 与两处菜单的「设置…」都走它。
/// 设置是 SwiftUI 的 Window 场景,openWindow 只在场景里的视图拿得到,
/// 菜单栏的图标与菜单一出现就把它登记到这里(`registersSettingsOpener()`)。还没登记时什么都不做
@MainActor
final class SettingsOpener {
    private var openWindow: (@MainActor (SettingsPage?) -> Void)?

    func register(_ openWindow: @escaping @MainActor (SettingsPage?) -> Void) {
        self.openWindow = openWindow
    }

    func open(at page: SettingsPage?) {
        guard let openWindow else {
            DebugLog.write("要打开设置,但菜单栏场景还没登记 openWindow:这次没打开")
            return
        }
        openWindow(page)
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
        content.onAppear { AppEnvironment.settingsOpener.register { SettingsWindow.open(openWindow, at: $0) } }
    }
}

extension View {
    func registersSettingsOpener() -> some View {
        modifier(SettingsOpenerRegistration())
    }
}

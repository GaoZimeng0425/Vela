import AppKit
import Foundation

/// 输入框 `/` 弹窗里的命令。执行在 ComposerMenuModel(经 ComposerCommandActions 接到各处)
enum ComposerCommand: Equatable, Sendable {
    case new, stop, compact, settings, permission, model
    /// 思考强度的一档(low / high / max)
    case effort(String)
    case mcp, skills, tasks, pin, reload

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
        case .effort(let level): "思考强度设为\(ComposerCommands.effortLabel(level))(重启 Vela 后生效)"
        case .mcp: "打开 ~/.vela/mcp.json"
        case .skills: "在 Finder 里打开 ~/.vela/skills"
        case .tasks: "打开或关上任务面板"
        case .pin: "对话窗口置顶 / 取消置顶"
        case .reload: "重新加载 skill、MCP、Agent 配置"
        }
    }
}

/// 命令表与默认的几个文件动作
enum ComposerCommands {
    /// 思考强度的可选值:与设置的模型页、`ModelPreferences.reasoningEffort` 认的一致
    static let effortLevels = ["low", "high", "max"]

    static func effortLabel(_ level: String) -> String {
        switch level {
        case "low": "低"
        case "high": "高"
        case "max": "最大"
        default: level
        }
    }

    /// 弹窗里的命令候选,按表的次序。`compactAvailable`、`reloadAvailable` 为假时不列 /compact、/reload(还没接线);
    /// `currentEffort` 那一档标为当前
    static func suggestions(currentEffort: String, compactAvailable: Bool, reloadAvailable: Bool = false) -> [ComposerSuggestion] {
        var commands: [ComposerCommand] = [.new, .stop]
        if compactAvailable { commands.append(.compact) }
        commands += [.settings, .permission, .model]
        commands += effortLevels.map { .effort($0) }
        commands += [.mcp, .skills, .tasks, .pin]
        if reloadAvailable { commands.append(.reload) }
        return commands.map { command in
            var item = ComposerSuggestion(action: .command(command), title: "/" + command.name,
                                          detail: command.detail, matchName: command.name)
            if case .effort(let level) = command { item.isCurrent = level == currentEffort }
            return item
        }
    }

    /// skill 库 → 弹窗的 skill 候选。读不出的文件不列(只用读出来的那些)
    static func skillSuggestions(_ loaded: SkillLibrary.Loaded) -> [ComposerSuggestion] {
        loaded.skills.map { ComposerSuggestion(action: .skill($0.name), title: "$" + $0.name, detail: $0.description, matchName: $0.name) }
    }

    /// 一个 skill 都没有时 Skills 组里的提示
    static let noSkillsHint = "~/.vela/skills 里还没有 skill"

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

/// 对话窗口接线:输入框 `/` 弹窗里接到应用别处的命令。重新开始、停止与菜单、Esc 同一路;任务面板同菜单的开关。
/// 放在这里不放 AppEnvironment.swift:那边已到行数上限
extension AppEnvironment {
    var composerCommands: ComposerCommandActions {
        ComposerCommandActions(
            startOver: { [weak self] in self?.startOverAgent() },
            stop: { [weak self] in self?.interruptAll() },
            toggleTaskPanel: { [weak self] in
                guard let settings = self?.taskPanel.settings else { return }
                settings.setOpen(!settings.isOpen)
            },
            // /reload 的摘要走状态浮窗的提示(有人在说话就先记着,说完再补显示)
            showNotice: { [weak self] text in self?.statusArbiter.notice(text) })
    }
}

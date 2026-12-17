import AppKit
import HotkeyCenter
import SwiftUI

/// 命令弹窗里要接到应用别处的动作(组装根接线;不给就什么都不做)
struct ComposerCommandActions {
    /// /new:重新开始对话(与菜单「重新开始对话」同一路)
    var startOver: @MainActor () -> Void = {}
    /// /stop:停止这一轮(同 Esc)
    var stop: @MainActor () -> Void = {}
    /// /compact:压缩上下文。nil = 还没接线,弹窗里不列这条
    var compact: (@MainActor () -> Void)? = nil
    /// /tasks:开关任务面板
    var toggleTaskPanel: @MainActor () -> Void = {}
    /// /reload:重新加载 skill、MCP、Agent 配置,返回给用户看的摘要。nil = 还没接线,弹窗里不列这条
    var reload: (@MainActor () async -> String)? = nil
    /// 给用户看的一句提示(/reload 的摘要用它显示)
    var showNotice: @MainActor (String) -> Void = { _ in }

    static let inert = ComposerCommandActions()
}

/// 输入框的「/ 与 $ 命令弹窗」:输入框上报光标前的文字与按键,这里定开合、候选、高亮,选中后改写输入框或执行命令。
/// 对话窗口控制器持有(同草稿);置顶、权限档下拉单、打开设置这几个由对话窗口内容接上(它们在视图那层)
@MainActor
final class ComposerMenuModel: ObservableObject {
    @Published private(set) var state = ComposerMenuState()

    var actions: ComposerCommandActions
    /// /pin(窗口控制器接)
    var togglePin: @MainActor () -> Void = {}
    /// /permission:打开输入框下方的权限档下拉单(对话窗口内容接)
    var openPermissionMenu: @MainActor () -> Void = {}
    /// /settings、/model:打开设置(对话窗口内容接,nil = 回到上次的分页)
    var openSettings: @MainActor (SettingsPage?) -> Void = { _ in }
    /// /mcp、/skills 打开文件与目录(测试换掉,不真去开 Finder)
    var openMCPConfig: @MainActor () -> Void = { ComposerCommands.openMCPConfig() }
    var openSkillsFolder: @MainActor () -> Void = { ComposerCommands.openSkillsFolder() }

    private let defaults: UserDefaults
    private let loadSkills: () -> SkillLibrary.Loaded
    /// 开着期间让出会话期的 Esc 打断键(它是全局热键,会先把 Esc 截走,同权限档下拉单)
    private let yieldEscape: @MainActor (Bool) -> Void
    private var yielding = false
    /// 排到下一拍执行(测试换成手动放行)
    private let nextTick: @MainActor (@escaping @MainActor () -> Void) -> Void
    /// 正在上报的那个输入框(改写文字、把焦点还回去)
    private weak var textView: NSTextView?

    init(actions: ComposerCommandActions = .inert, defaults: UserDefaults = .standard,
         loadSkills: @escaping () -> SkillLibrary.Loaded = { SkillLibrary.load(from: VelaHome.url("skills")) },
         yieldEscape: @escaping @MainActor (Bool) -> Void = { $0 ? SessionEscape.beginYield() : SessionEscape.endYield() },
         nextTick: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
             DispatchQueue.main.async { MainActor.assumeIsolated(work) }
         }) {
        self.actions = actions
        self.nextTick = nextTick
        self.defaults = defaults
        self.loadSkills = loadSkills
        self.yieldEscape = yieldEscape
    }

    // MARK: - 输入框上报

    /// 文字或光标变了。输入法组字中不处理;选了一段文字(不是光标)就收起
    func textChanged(in textView: NSTextView) {
        self.textView = textView
        guard !textView.hasMarkedText() else { return }
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return change { $0.blur() } }
        let before = (textView.string as NSString).substring(to: min(selection.location, (textView.string as NSString).length))
        change { $0.update(beforeCursor: before, load: catalog) }
    }

    /// 输入框的编辑命令:弹窗开着时接管上下键、回车与 Tab、Esc。返回 true = 接管了,输入框别再处理
    func handle(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            guard state.selected != nil else { return false }
            change { $0.move(by: selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1) }
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            guard let selected = state.selected else { return false }  // 没候选:回车照常发送
            pick(selected)
            return true
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            guard state.isOpen else { return false }
            change { $0.dismiss() }
            return true
        default:
            return false
        }
    }

    /// 窗口不再是 key:收起
    func close() {
        change { $0.blur() }
    }

    /// 输入框失焦:推迟到下一拍再收起——点弹窗里的行万一先让输入框失了焦,这一拍里到达的点击照常选中;
    /// 到那时焦点又回到输入框(选中后会还回去)就不收
    func editingEnded() {
        nextTick { [weak self] in
            guard let self else { return }
            if let textView, textView.window?.firstResponder === textView { return }
            close()
        }
    }

    // MARK: - 弹窗上的指针

    func hover(_ suggestion: ComposerSuggestion) {
        change { $0.highlight(suggestion) }
    }

    /// 选中一条:命令删掉 token 立刻执行;skill 把 token 换成 `$name `(不发送)
    func pick(_ suggestion: ComposerSuggestion) {
        change { $0.blur() }
        switch suggestion.action {
        case .skill(let name):
            rewriteToken(with: "$\(name) ", candidate: name)
        case .command(let command):
            rewriteToken(with: "", candidate: command.name)
            run(command)
        }
    }

    // MARK: - 内部

    private func run(_ command: ComposerCommand) {
        switch command {
        case .new: actions.startOver()
        case .stop: actions.stop()
        case .compact: actions.compact?()
        case .settings: openSettings(nil)
        case .model: openSettings(.models)
        case .permission: openPermissionMenu()
        case .effort(let level): defaults.set(level, forKey: ModelPreferences.effortKey)
        case .mcp: openMCPConfig()
        case .skills: openSkillsFolder()
        case .tasks: actions.toggleTaskPanel()
        case .pin: togglePin()
        case .reload:
            guard let reload = actions.reload else { return }
            let show = actions.showNotice
            Task { @MainActor in show(await reload()) }
        }
    }

    /// 弹出那一刻现读:命令表(标出当前的思考强度)与 skill 库
    private func catalog() -> ComposerCatalog {
        let effort = defaults.string(forKey: ModelPreferences.effortKey) ?? ModelPreferences.defaultEffort
        return ComposerCatalog(
            commands: ComposerCommands.suggestions(currentEffort: effort, compactAvailable: actions.compact != nil,
                                                  reloadAvailable: actions.reload != nil),
            skills: ComposerCommands.skillSuggestions(loadSkills()),
            skillsHint: ComposerCommands.noSkillsHint)
    }

    /// 改写光标前的触发 token(经输入框自己的编辑路径:撤销、绑定的草稿都跟着走),焦点留在输入框
    private func rewriteToken(with insert: String, candidate: String) {
        guard let textView else { return }
        let text = textView.string as NSString
        let cursor = min(textView.selectedRange().location, text.length)
        guard let result = ComposerTriggers.replacing(before: text.substring(to: cursor), after: text.substring(from: cursor),
                                                       with: insert, candidate: candidate) else { return }
        let whole = NSRange(location: 0, length: text.length)
        if textView.shouldChangeText(in: whole, replacementString: result.text) {
            textView.replaceCharacters(in: whole, with: result.text)
            textView.didChangeText()
        }
        textView.setSelectedRange(NSRange(location: result.cursor, length: 0))
        textView.window?.makeFirstResponder(textView)
    }

    /// 改状态,并按开合让出或收回 Esc
    private func change(_ mutate: (inout ComposerMenuState) -> Void) {
        mutate(&state)
        if state.isOpen != yielding {
            yielding = state.isOpen
            yieldEscape(yielding)
        }
    }
}

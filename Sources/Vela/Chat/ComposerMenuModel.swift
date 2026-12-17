import AppKit
import HotkeyCenter
import Session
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
    /// /settings、/model:打开设置(nil = 回到上次的分页)。组装根经菜单栏场景的 openWindow 接
    var openSettings: @MainActor (SettingsPage?) -> Void = { _ in }
    /// 选中 /resume 后列出的旧对话(弹出时就在后台读)。nil = 还没接线,弹窗里不列 /resume
    var listResumable: (@MainActor () async -> [ResumableConversation])? = nil
    /// /resume 选中一条旧对话:切回它
    var resume: @MainActor (String) -> Void = { _ in }

    static let inert = ComposerCommandActions()
}

/// 输入框的「/ 与 $ 命令弹窗」:输入框上报光标前的文字与按键,这里定开合、候选、高亮,选中后改写输入框或执行命令。
/// 对话窗口控制器持有(同草稿);置顶由窗口控制器接,权限档下拉单由对话窗口内容接(ComposerMenuHookup)
@MainActor
final class ComposerMenuModel: ObservableObject {
    @Published private(set) var state = ComposerMenuState()

    var actions: ComposerCommandActions
    /// /pin(窗口控制器接)
    var togglePin: @MainActor () -> Void = {}
    /// /permission:打开输入框下方的权限档下拉单(对话窗口内容接;nil = 没有权限档菜单,不列这条)
    var openPermissionMenu: (@MainActor () -> Void)?
    /// /mcp、/skills 打开文件与目录(测试换掉,不真去开 Finder)
    var openMCPConfig: @MainActor () -> Void = { ComposerCommands.openMCPConfig() }
    var openSkillsFolder: @MainActor () -> Void = { ComposerCommands.openSkillsFolder() }

    private let defaults: UserDefaults
    private let loadSkills: @Sendable () -> SkillLibrary.Loaded
    /// 上一次读到的 skill 候选(nil = 还没读完过一次):弹出时先用它,后台读完再刷新
    private var skillCache: [ComposerSuggestion]?
    /// 正在后台读 skill 库的那一趟(测试等它读完)
    private(set) var skillLoad: Task<Void, Never>?
    /// 上一次读到的旧对话(nil = 还没读完过一次):进旧对话列表时先用它,后台读完再刷新(同 skill)
    private var resumeCache: [ResumableConversation]?
    /// 正在后台读旧对话的那一趟(测试等它读完)
    private(set) var resumeLoad: Task<Void, Never>?
    /// ⇧ 有没有按着(⇧回车交回输入框换行;测试换掉)
    private let isShiftDown: @MainActor () -> Bool
    /// 让读屏念一句(高亮变了时;测试换掉)
    private let announce: @MainActor (String) -> Void
    /// 指针在弹窗上:失焦不收(点击还在路上)
    private var pointerInside = false
    /// 输入框失焦了、焦点还没回来:指针一离开弹窗就收
    private var blurPending = false
    /// 开着期间让出会话期的 Esc 打断键(它是全局热键,会先把 Esc 截走,同权限档下拉单)
    private let yieldEscape: @MainActor (Bool) -> Void
    private var yielding = false
    /// 排到下一拍执行(测试换成手动放行)
    private let nextTick: @MainActor (@escaping @MainActor () -> Void) -> Void
    /// 正在上报的那个输入框(改写文字、把焦点还回去)
    private weak var textView: NSTextView?

    init(actions: ComposerCommandActions = .inert, defaults: UserDefaults = .standard,
         loadSkills: @escaping @Sendable () -> SkillLibrary.Loaded = { SkillLibrary.load(from: VelaHome.url("skills")) },
         yieldEscape: @escaping @MainActor (Bool) -> Void = { $0 ? SessionEscape.beginYield() : SessionEscape.endYield() },
         nextTick: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
             DispatchQueue.main.async { MainActor.assumeIsolated(work) }
         },
         isShiftDown: @escaping @MainActor () -> Bool = { NSApp.currentEvent?.modifierFlags.contains(.shift) == true },
         announce: @escaping @MainActor (String) -> Void = ComposerMenuModel.postAnnouncement) {
        self.actions = actions
        self.isShiftDown = isShiftDown
        self.announce = announce
        self.nextTick = nextTick
        self.defaults = defaults
        self.loadSkills = loadSkills
        self.yieldEscape = yieldEscape
    }

    // MARK: - 输入框上报

    /// 文字或光标变了。输入法组字中不处理;选了一段文字(不是光标)就收起
    func textChanged(in textView: NSTextView) {
        self.textView = textView
        blurPending = false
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
            // ⇧回车交回输入框换行(Tab 不看 ⇧)
            if selector == #selector(NSResponder.insertNewline(_:)), isShiftDown() { return false }
            // 没候选:回车照常发送;旧对话列表里没有可选的(还在读、没有、对不上)也不发出去
            guard let selected = state.selected else { return state.picker != nil }
            pick(selected)
            return true
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            guard state.isOpen else { return false }
            // 在旧对话列表里:先删掉 /resume 之后的过滤串,文字回到「…/resume」,与退回的命令列表(高亮 /resume)对得上
            if let picker = state.picker { clearFilterText(picker) }
            change { $0.dismiss() }
            return true
        default:
            return false
        }
    }

    /// 窗口不再是 key、对话窗口内容消失、输入框被程序改了字:收起
    func close() {
        blurPending = false
        // 收起就不再等后台读盘:读 skill 库、读旧对话那两趟作废(读旧对话的在下一本之前停下,ADR-0032)
        skillLoad?.cancel()
        resumeLoad?.cancel()
        change { $0.blur() }
    }

    /// 输入框失焦:推迟到下一拍再收起,点弹窗里的行万一先让输入框失了焦,这一拍里到达的点击照常选中。
    /// 到那时焦点又回到输入框(选中后会还回去)就不收;指针还在弹窗上也不收,等它离开再收
    func editingEnded() {
        nextTick { [weak self] in
            guard let self else { return }
            if let textView, textView.window?.firstResponder === textView { return }
            if pointerInside {
                blurPending = true
            } else {
                close()
            }
        }
    }

    /// 指针进出弹窗(列表的 onHover)
    func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        if !inside, blurPending { close() }
    }

    // MARK: - 弹窗上的指针

    func hover(_ suggestion: ComposerSuggestion) {
        change { $0.highlight(suggestion) }
    }

    /// 选中一条:命令删掉 token 立刻执行;skill 把 token 换成 `$name `(不发送);
    /// /resume 不收起,弹窗原地换成旧对话列表;旧对话收起、清掉输入框里的 /resume 与过滤串,切回那段
    func pick(_ suggestion: ComposerSuggestion) {
        blurPending = false
        if suggestion.action == .command(.resume) { return openResumePicker() }
        let picker = state.picker
        change { $0.blur() }
        switch suggestion.action {
        case .skill(let name):
            rewriteToken(with: "$\(name) ", candidate: name)
        case .command(let command):
            rewriteToken(with: "", candidate: command.name)
            run(command)
        case .conversation(let id):
            if let picker { clearPickerText(picker) }
            // 切回后当前这本归档、切回那本不再是旧账:下次重读,不用这份旧表;
            // 还在读的那趟也作废,免得切回前读出的表在切回后写回来
            resumeCache = nil
            resumeLoad?.cancel()
            actions.resume(id)
        }
    }

    // MARK: - 内部

    private func run(_ command: ComposerCommand) {
        switch command {
        case .new: actions.startOver()
        case .stop: actions.stop()
        case .compact: actions.compact?()
        case .settings: actions.openSettings(nil)
        case .model: actions.openSettings(.models)
        case .permission: openPermissionMenu?()
        case .effort(let level): defaults.set(level, forKey: ModelPreferences.effortKey)
        case .mcp: openMCPConfig()
        case .skills: openSkillsFolder()
        case .tasks: actions.toggleTaskPanel()
        case .pin: togglePin()
        case .resume: openResumePicker()  // pick 已先接走,这里只为穷尽
        case .reload:
            guard let reload = actions.reload else { return }
            let show = actions.showNotice
            Task { @MainActor in show(await reload()) }
        }
    }

    /// 弹出那一刻的候选:命令表(标出当前的思考强度)现读;skill 先用上次读到的,同时在后台重读一遍
    private func catalog() -> ComposerCatalog {
        refreshSkills()
        refreshResumables()
        return makeCatalog()
    }

    private func makeCatalog() -> ComposerCatalog {
        let effort = defaults.string(forKey: ModelPreferences.effortKey) ?? ModelPreferences.defaultEffort
        let commands = ComposerCommands.suggestions(currentEffort: effort, compactAvailable: actions.compact != nil,
                                                    reloadAvailable: actions.reload != nil,
                                                    permissionAvailable: openPermissionMenu != nil,
                                                    resumeAvailable: actions.listResumable != nil)
        return ComposerCatalog(
            commands: commands,
            skills: skillCache ?? [],
            skillsHint: skillCache == nil ? ComposerCommands.loadingSkillsHint : ComposerCommands.noSkillsHint)
    }

    /// 在后台读 skill 库(读盘不占主线程),读完记下;弹窗还开着就换上新的候选
    private func refreshSkills() {
        let load = loadSkills
        skillLoad?.cancel()  // 上一趟还没读完就作废,只认最新这一趟
        skillLoad = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { load() }.value
            guard let self, !Task.isCancelled else { return }
            skillCache = ComposerCommands.skillSuggestions(loaded)
            let catalog = makeCatalog()
            change { $0.replaceCatalog(catalog) }
        }
    }

    /// 在后台读能切回的旧对话(读盘在主 Agent 那边放后台),读完记下;正在旧对话列表里就换上
    private func refreshResumables() {
        guard let list = actions.listResumable else { return }
        resumeLoad?.cancel()
        resumeLoad = Task { [weak self] in
            let loaded = await list()
            guard let self, !Task.isCancelled else { return }
            resumeCache = loaded
            let rows = ComposerCommands.conversationRows(loaded)
            change { $0.replacePickerRows(rows) }
        }
    }

    /// 选中 /resume:输入框里的 token 补成 `/resume`(不发送),弹窗原地换成旧对话列表。
    /// 先用记下的那份;没有、也没在读(读的那趟被作废了)就现读
    private func openResumePicker() {
        rewriteToken(with: "/resume", candidate: "resume")
        guard let textView else { return }
        let text = textView.string as NSString
        let anchor = text.substring(to: min(textView.selectedRange().location, text.length))
        // 补全没落到光标前(改写被拒等):文字与列表对不上,不进列表,收起
        guard anchor.hasSuffix(Self.resumeToken) else { return change { $0.blur() } }
        if resumeCache == nil, resumeLoad?.isCancelled != false { refreshResumables() }
        let rows = resumeCache.map(ComposerCommands.conversationRows)
        change { $0.openPicker(anchor: anchor, rows: rows) }
    }

    /// 选中一段旧对话后:删掉输入框里的 `/resume` 与其后的过滤串(到光标为止),前面的字留着
    private func clearPickerText(_ picker: ComposerPicker) {
        guard let textView else { return }
        let text = textView.string as NSString
        let cursor = min(textView.selectedRange().location, text.length)
        guard picker.anchor.hasSuffix(Self.resumeToken) else { return }  // 进列表时就该以 /resume 结尾;不是就不删字
        deleteText(from: picker.anchor.utf16.count - Self.resumeToken.utf16.count, in: textView)
    }

    /// Esc 退回命令列表前:删掉 /resume 之后的过滤串(含空格),光标前的文字回到进列表那一刻
    private func clearFilterText(_ picker: ComposerPicker) {
        guard let textView, picker.anchor.hasSuffix(Self.resumeToken) else { return }
        let text = textView.string as NSString
        let before = text.substring(to: min(textView.selectedRange().location, text.length))
        guard before.hasPrefix(picker.anchor), before != picker.anchor else { return }
        deleteText(from: picker.anchor.utf16.count, in: textView)
    }

    /// 删掉从 `start`(UTF-16)到光标的字,经输入框自己的编辑路径(撤销、草稿跟着走),焦点留在输入框
    private func deleteText(from start: Int, in textView: NSTextView) {
        let cursor = min(textView.selectedRange().location, (textView.string as NSString).length)
        guard start >= 0, start <= cursor else { return }
        let range = NSRange(location: start, length: cursor - start)
        if textView.shouldChangeText(in: range, replacementString: "") {
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
        }
        textView.setSelectedRange(NSRange(location: start, length: 0))
        textView.window?.makeFirstResponder(textView)
    }

    private static let resumeToken = "/resume"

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

    /// 改状态,并按开合让出或收回 Esc;高亮换了一条就让读屏念出来。
    /// 新旧状态一样就不写回(不发 @Published 的变更);收起时忘掉指针在弹窗上的记号——弹窗没了,不会再来 hover(false)
    private func change(_ mutate: (inout ComposerMenuState) -> Void) {
        var next = state
        mutate(&next)
        if !next.isOpen { pointerInside = false }
        guard next != state else { return }
        let before = state.selected
        state = next
        if let selected = state.selected, selected != before {
            announce(selected.detail.isEmpty ? selected.title : "\(selected.title),\(selected.detail)")
        }
        if state.isOpen != yielding {
            yielding = state.isOpen
            yieldEscape(yielding)
        }
    }

    /// 读屏朗读(VoiceOver 没开时系统不念)
    static func postAnnouncement(_ text: String) {
        NSAccessibility.post(element: NSApp.keyWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

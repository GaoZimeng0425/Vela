import AppKit
import Session
import SwiftUI
import TaskBoard

/// 待办面板的窗口壳(ADR-0056 第 1–3 条):照任务面板那一套——不夺焦(`canBecomeKey / canBecomeMain` 都 false)、
/// 浮在最前(层级随置顶开关走,与对话窗口同一档)、首击放行、失焦不收、能拖,位置 `setFrameAutosaveName` 记住。
/// 面板改账程序直接改(`store.modify`,第 6 条);账变了经 `refresh()` 重读,看板的卡一变也重读(交接状态跟着看板走)。
/// 「交给 Vela」不由程序直接派:把那句固定话经 `handoffSend` 发进对话(第 8 条)。
/// 窗口壳经 `makeWindow` 注入(测试给假面板,不拉起真窗口)
@MainActor
final class TodoPanelController: NSObject, ObservableObject {
    let settings: TodoPanelSettings
    let store: any TodoStoring
    let board: TaskLedger
    /// 「⋯ → 交给 Vela」把这句固定话发进对话(组装根接 `InputEntries.sendTyped`)
    let handoffSend: @MainActor (String) -> Void
    /// 撤销放回之后补收尾(交接协调器 `settleAfterRestore`)
    let settleAfterRestore: @MainActor (Int) -> Void
    private let makeWindow: @MainActor (NSSize) -> any TodoPanelWindowing
    private var window: (any TodoPanelWindowing)?
    /// 跟看板走的订阅(开着时才订:交接状态那一小字跟着卡的列走)
    private var boardWatching: Task<Void, Never>?

    /// 现在的账(视图读这个;`refresh()` 在账写盘、看板变化时重读)
    @Published private(set) var book = TodoBook()
    /// 最近一次删掉的条(撤销条;只显示最近一次,新删除替换;面板关掉即清,`deleted` 记录仍在账里)
    @Published private(set) var lastRemoved: TodoItem?
    /// 三种看法(今天 / 全部 / 已完成);面板关掉回「今天」
    @Published var view: TodoQuery.View = .today

    init(store: any TodoStoring, board: TaskLedger,
         handoffSend: @escaping @MainActor (String) -> Void,
         settleAfterRestore: @escaping @MainActor (Int) -> Void,
         settings: TodoPanelSettings = TodoPanelSettings(),
         makeWindow: @escaping @MainActor (NSSize) -> any TodoPanelWindowing = { size in
             TodoPanelWindow(size: size, autosave: TodoPanelWindow.autosaveName)
         }) {
        self.store = store
        self.board = board
        self.handoffSend = handoffSend
        self.settleAfterRestore = settleAfterRestore
        self.makeWindow = makeWindow
        self.settings = settings
        super.init()
        settings.onChange = { [weak self] in self?.apply() }
    }

    /// 按开关把窗口摆成该有的样子(启动时调一次:上次开着就开)
    func apply() {
        objectWillChange.send()
        guard settings.isOpen else {
            boardWatching?.cancel()
            boardWatching = nil
            closeWindow()
            lastRemoved = nil // 撤销条只活在面板开着的时候(第 7 条)
            refresh()
            return
        }
        if window == nil {
            window = makeWindow(NSSize(width: Self.size.width, height: Self.size.height))
            window?.contentView = FirstClickHostingView(rootView: TodoPanelRoot(controller: self))
            window?.onClose = { [weak self] in self?.settings.setOpen(false) } // 用户关的:面板关了,记账
        }
        applyLevel()
        window?.orderFront()
        refresh()
        watchBoard()
    }

    /// 置顶:与对话窗口、任务面板同一个层级(比状态浮窗低一级,字幕与放行卡不被挡)
    private func applyLevel() {
        window?.level = settings.isPinned ? ChatWindowController.pinnedLevel : .normal
        window?.collectionBehavior = settings.isPinned ? ChatWindowController.pinnedBehavior : []
    }

    /// 账变了重读一次(写盘广播、看板变化都接到这)
    func refresh() {
        book = store.read()
    }

    // MARK: - 测试口

    var isWindowVisible: Bool { window?.isVisible ?? false }
    var windowLevel: NSWindow.Level? { window?.level }
    var windowCollectionBehavior: NSWindow.CollectionBehavior? { window?.collectionBehavior }
    /// 模拟用户点外框上的关闭
    func closeByUser() { window?.closeByUser() }

    // MARK: - 面板改账(程序直接改,不过主 Agent、不开一轮;ADR-0056 第 6 条)

    /// 点圆圈:勾掉 / 重开
    func toggleDone(_ id: Int) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].completedAt = book.items[index].isDone ? nil : Date()
        }
    }

    func setPriority(_ id: Int, _ priority: TodoPriority?) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].priority = priority
        }
    }

    /// 「今天做」开关
    func setDoToday(_ id: Int, _ on: Bool) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].doToday = on
        }
    }

    /// 改到期(挑日期、明天、清除都走这里;只有日期)
    func setDueDate(_ id: Int, _ due: Date?) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].due = due
            book.items[index].dueHasTime = false
        }
    }

    /// 「⋯ → 删除」:整条移进 `deleted`(编号不复用),撤销条出这条
    func remove(_ id: Int) {
        guard let removed = book.items.first(where: { $0.id == id }) else { return }
        lastRemoved = removed
        modify { $0.remove(id, at: Date()) }
    }

    /// 撤销条上的「撤销」:原条整条放回(编号不变、交接字段原样),放回后补一次收尾(第 7、11 条)
    func undoRemove() {
        guard let removed = lastRemoved else { return }
        let id = removed.id
        modify { _ = $0.restore(id) }
        lastRemoved = nil
        settleAfterRestore(id)
    }

    /// 「⋯ → 交给 Vela」:把那句固定话发进对话(第 8 条;开不开这轮由主 Agent 接了话再说)
    func handOff(_ id: Int) {
        guard let item = book.items.first(where: { $0.id == id }) else { return }
        handoffSend(TodoHandoffSentence.render(number: item.id, title: item.title))
    }

    /// 开着交接(有交接、结局为空、看板上那件没结束):「⋯」里那一项变灰(第 12 条)
    func isHandingOff(_ item: TodoItem) -> Bool {
        guard let handoff = item.handoff, handoff.isOpen else { return false }
        return board.card(taskID: handoff.taskID).map { !$0.column.isFinished } ?? true
    }

    /// 行上的交接状态那一小字(第 9 条):「已交给 Vela · t-xxxx(进行中)」;没办成写「没办成」。
    /// 已完成的条目不出(那行在「已完成」看法里,勾的状态自己说了)
    func handoffStatus(of item: TodoItem) -> String? {
        guard let handoff = item.handoff, !item.isDone else { return nil }
        let phase: String
        if let outcome = handoff.outcome, outcome.isUnfinished {
            phase = "没办成"
        } else if let column = board.card(taskID: handoff.taskID)?.column {
            phase = Self.phaseName(column)
        } else {
            phase = "进行中"
        }
        return "已交给 Vela · \(handoff.taskID)(\(phase))"
    }

    /// 看板的列在行上的人话(与任务卡的列名同一套)
    private static func phaseName(_ column: TaskColumn) -> String {
        switch column {
        case .dispatched: "已派"
        case .running: "进行中"
        case .awaitingApproval: "等放行"
        case .completed, .failed, .stopped: "进行中" // 结局没记上时按还在办写(协调器结清后 outcome 会接上)
        }
    }

    private func modify(_ change: @escaping @Sendable (inout TodoBook) -> Void) {
        do {
            _ = try store.modify(change)
        } catch {
            DebugLog.write("待办面板没改成账:\(error)") // 写不了盘:重读回旧账
        }
        refresh() // 写盘广播(组装根接的)也会叫一次;这里直接刷,不接广播的场合(测试)也看得到
    }

    // MARK: - 窗口

    /// 面板的默认大小(照任务面板列表样式那一档,`docs/design/todo-panel.md`)
    static let size = NSSize(width: 380, height: 520)

    private func closeWindow() {
        guard let window else { return }
        self.window = nil
        window.close()
    }

    private func watchBoard() {
        guard boardWatching == nil else { return }
        boardWatching = Task { @MainActor [weak self, board] in
            let changes = board.cardChanges()
            for await _ in changes {
                guard let self else { break }
                self.refresh() // 卡的列变了 → 交接状态那一小字跟着重画
            }
        }
    }
}

/// 待办面板的窗口壳要会的事(测试给假面板:不拉起真窗口,只记配置与调用)
@MainActor
protocol TodoPanelWindowing: AnyObject {
    var isVisible: Bool { get }
    var level: NSWindow.Level { get set }
    var collectionBehavior: NSWindow.CollectionBehavior { get set }
    var contentView: NSView? { get set }
    /// 控制器接的「用户关了」回调(真窗口经 `windowWillClose` 转;测试直接叫 `closeByUser`)
    var onClose: (@MainActor () -> Void)? { get set }
    /// 置前(绝不 makeKey)
    func orderFront()
    /// 程序关(面板开关拨了)
    func close()
    /// 用户点的关闭(外框上的关闭键)
    func closeByUser()
}

/// 待办面板的窗口:绝不成为 key / main(与任务面板同一条坑,ADR-0056 第 2 条)。
/// 否则用户点过面板后,干活 Agent 模拟的按键可能落进面板,而不是它正在操作的前台应用。
/// 代价:面板上的字不能选中复制(改、勾、删都点得动,不看字选字)
final class TodoPanelWindow: NSPanel {
    /// 位置记在用户默认值里(重启照旧;第 3 条:不另存)
    nonisolated static let autosaveName = "VelaTodoPanel"
    /// 用户关了 → 控制器记账(开关存盘);程序关之前控制器先摘回调
    var onClose: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func close() {
        onClose = nil // 程序关的不算用户关的
        super.close()
    }
}

extension TodoPanelWindow: TodoPanelWindowing {
    func orderFront() {
        orderFrontRegardless() // 不夺焦:Vela 不切到前台
        DispatchQueue.main.async { self.invalidateShadow() }
    }

    /// 用户点的关闭:先交回调再走系统的关闭流程
    func closeByUser() {
        onClose?()
        onClose = nil
        performClose(nil)
    }
}

extension TodoPanelWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
    }
}

/// 真窗口的造法(照任务面板 `makePanel` 那一整套坑)
@MainActor
extension TodoPanelWindow {
    convenience init(size: NSSize, autosave: String?) {
        self.init(contentRect: NSRect(origin: .zero, size: size),
                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        title = "待办面板" // 标题栏藏着,给读屏与窗口列表认
        CardWindowKeys.install(in: self)
        standardWindowButton(.closeButton)?.toolTip = "关闭(待办都留着;菜单或热键再打开)"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true // 整块背景都能拖
        hidesOnDeactivate = false // Vela 平时不在前台,面板要一直看得见
        becomesKeyOnlyIfNeeded = true
        allowsToolTipsWhenApplicationIsInactive = true // 截断的标题靠悬停看全,Vela 平时不在前台
        isReleasedWhenClosed = false
        delegate = self
        if let autosave {
            if !setFrameUsingName(autosave) { center() }
            setFrameAutosaveName(autosave)
        }
    }
}

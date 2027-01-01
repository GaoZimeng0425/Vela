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
    /// 看板上「添加一列…」「改名…」把一句引子填进对话窗口的输入框(ADR-0065 第 7 条;组装根接 `ChatWindowController.prefill`)。
    /// 面板不成为键盘焦点,打不了字,名字由用户补在引子后面说出去
    let requestDraft: @MainActor (String) -> Void
    private let makeWindow: @MainActor (NSSize) -> any TodoPanelWindowing
    private var window: (any TodoPanelWindowing)?
    /// 「挑日期」的小面板与它的本地事件监视器(点小面板与待办面板之外即收)
    private let makeDatePanel: @MainActor (Date) -> any DatePanelShowing
    private var datePanel: (any DatePanelShowing)?
    private var datePanelMonitor: Any?
    /// 跟看板走的订阅(开着时才订:交接状态那一小字跟着卡的列走)
    private var boardWatching: Task<Void, Never>?

    /// 现在的账(视图读这个;`refresh()` 在账写盘、看板变化时重读)
    @Published private(set) var book = TodoBook()
    /// 最近一次删掉的条(撤销条;只显示最近一次,新删除替换;面板关掉即清,`deleted` 记录仍在账里)
    @Published private(set) var lastRemoved: TodoItem?
    /// 四种看法(看板 / 今天 / 全部 / 已完成,ADR-0065);面板关掉回「看板」
    @Published var view: TodoPanelLens = .board
    /// 顶上的三格:待办 / 定时 / 记忆(2027-01-01 用户定);面板关掉回「待办」
    @Published var tab: PanelTab = .todo {
        didSet { if tab != .todo { closeDatePicker() } }
    }

    /// 「定时」那一格:列哪几条(与定时胶囊同一份)、怎么改(与设置页同一份);没接(测试)就是空的
    let schedule: (offer: ScheduleCapsuleOffer, editing: TriggerSettingsModel)?
    /// 「记忆」那一格的数据;没接(测试)就是空的
    let memory: MemoryPanelModel?

    init(store: any TodoStoring, board: TaskLedger,
         handoffSend: @escaping @MainActor (String) -> Void,
         settleAfterRestore: @escaping @MainActor (Int) -> Void,
         settings: TodoPanelSettings = TodoPanelSettings(), schedule: (offer: ScheduleCapsuleOffer, editing: TriggerSettingsModel)? = nil,
         memory: MemoryPanelModel? = nil,
         requestDraft: @escaping @MainActor (String) -> Void = { _ in },
         makeWindow: @escaping @MainActor (NSSize) -> any TodoPanelWindowing = { size in
             TodoPanelWindow(size: size, autosave: TodoPanelWindow.autosaveName)
         },
         makeDatePanel: @escaping @MainActor (Date) -> any DatePanelShowing = { initial in
             TodoDatePickerPanel(initial: initial)
         }) {
        self.store = store
        self.board = board
        self.handoffSend = handoffSend
        self.settleAfterRestore = settleAfterRestore
        self.requestDraft = requestDraft
        self.makeWindow = makeWindow
        self.makeDatePanel = makeDatePanel
        self.settings = settings
        self.schedule = schedule
        self.memory = memory
        super.init()
        settings.onChange = { [weak self] in self?.apply() }
    }

    /// 按开关把窗口摆成该有的样子(启动时调一次:上次开着就开)
    func apply() {
        objectWillChange.send()
        guard settings.isOpen else {
            boardWatching?.cancel()
            boardWatching = nil
            closeDatePicker()
            closeWindow()
            tab = .todo
            view = .board // 关掉再开回「看板」(docs/design/todo-panel.md;评审建议 4)
            lastRemoved = nil // 撤销条只活在面板开着的时候(第 7 条)
            refresh()
            return
        }
        if window == nil {
            window = makeWindow(NSSize(width: Self.size.width, height: Self.size.height))
            window?.contentView = FirstClickHostingView(rootView: TodoPanelRoot(controller: self))
            window?.onClose = { [weak self] in self?.closedByUser() }
        }
        applyLevel()
        window?.orderFront()
        refresh()
        watchBoard()
    }

    /// 对话窗口的三粒胶囊:开着这一格就收起,否则换到这一格
    func toggle(_ tab: PanelTab) {
        guard !settings.isOpen || self.tab != tab else { return settings.setOpen(false) }
        show(tab)
    }

    /// 打开面板并换到这一格,提到前面(`/memory`)
    func show(_ tab: PanelTab) {
        self.tab = tab
        if settings.isOpen { window?.orderFront() } else { settings.setOpen(true) }
    }

    /// 用户关了(外框上的关闭键):窗已经不在,这边也放下它——开关一变 `apply()` 会来关窗,别让它对着正在关的窗再关一遍
    private func closedByUser() {
        window = nil
        settings.setOpen(false)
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
    var isDatePickerVisible: Bool { datePanel?.isVisible ?? false }
    /// 模拟用户点外框上的关闭
    func closeByUser() { window?.closeByUser() }

    // MARK: - 「挑日期」的小面板(评审意见 3:不挂在菜单项上,面板自己弹,绝不夺焦)

    /// 「⋯ → 挑日期…」:菜单自然收起,由面板弹一扇自己的小 DatePicker 面板,摆在待办面板窗的右沿
    func openDatePicker(for id: Int) {
        guard let window, let item = book.items.first(where: { $0.id == id }) else { return }
        closeDatePicker()
        let panel = makeDatePanel(item.due ?? Calendar.current.startOfDay(for: Date()))
        panel.onPick = { [weak self] date in
            self?.setDueDate(id, date)
            self?.closeDatePicker()
        }
        panel.onClear = { [weak self] in
            self?.setDueDate(id, nil)
            self?.closeDatePicker()
        }
        datePanel = panel
        panel.show(rightOf: window.frame)
        // 本地事件监视器:点小面板与待办面板之外就收(小面板关时撤掉;评审意见 3)
        datePanelMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let eventWindow = event.window else {
                self?.outsideClick(at: NSPoint(x: -10_000, y: -10_000))
                return event
            }
            let screenPoint = eventWindow.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero)).origin
            self.outsideClick(at: screenPoint)
            return event
        }
    }

    /// 点了小面板与待办面板之外的任何地方(监视器调;测试直接调):关小面板、不写账
    func outsideClick(at point: NSPoint) {
        guard let panel = datePanel else { return }
        if panel.frame.contains(point) || (window?.frame.contains(point) ?? false) { return }
        closeDatePicker()
    }

    /// 收掉小面板与它的监视器
    func closeDatePicker() {
        guard datePanel != nil else { return }
        if let monitor = datePanelMonitor {
            NSEvent.removeMonitor(monitor)
            datePanelMonitor = nil
        }
        datePanel?.close()
        datePanel = nil
    }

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

    // MARK: - 看板(ADR-0065):拖到哪一列、列的加减改名

    /// 看板上的几列:用户定的列在前,每列里是没做完的条(排序同「全部」);最后那列虚拟的「已完成」
    var boardColumns: [TodoBoardColumn] {
        let groups = Dictionary(grouping: TodoQuery.items(book, view: .all, now: Date(), calendar: .current)) { book.column(of: $0)?.id ?? "" }
        let done = book.items.filter(\.isDone).sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        let doneColumn = TodoBoardColumn(kind: .done, items: Array(done.prefix(TodoBoardColumn.doneLimit)),
                                         omitted: max(0, done.count - TodoBoardColumn.doneLimit))
        return book.columns.map { TodoBoardColumn(kind: .user($0), items: groups[$0.id] ?? []) } + [doneColumn]
    }

    /// 看板上把一条拖到哪一列:拖进「已完成」= 勾掉;从「已完成」拖回一列 = 重开并换列;换列只改 `columnID`。
    /// 已经在那儿了(拖回原列、做完的再拖进「已完成」)不动账,不白写一次盘
    func move(_ id: Int, to column: TodoBoardColumn) {
        guard let item = book.items.first(where: { $0.id == id }) else { return }
        if column.isDone {
            guard !item.isDone else { return }
        } else {
            guard item.columnID != column.column?.id || item.isDone else { return }
        }
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            if column.isDone {
                book.items[index].completedAt = Date()
            } else {
                book.items[index].columnID = column.column?.id
                book.items[index].completedAt = nil
            }
        }
    }

    /// 列头「⋯ → 删除这一列…」:里面的待办挪到第一列(只剩一列时账不动)
    func removeColumn(_ column: TodoColumn) {
        modify { $0.removeColumn(id: column.id) }
    }

    /// 「添加一列…」:面板打不了字,把引子填进对话窗口的输入框,名字由用户补在后面说出去(引子的字句在 `TodoPanelDraft`)
    func requestAddColumn() { requestDraft(TodoPanelDraft.addColumn) }

    /// 列头「⋯ → 改名…」:同上,引子里带着现在的名字
    func requestRenameColumn(_ column: TodoColumn) {
        requestDraft(TodoPanelDraft.renameColumn(column.name))
    }

    /// 「⋯ → 删除」:整条移进 `deleted`(编号不复用),撤销条出这条;挑日期的小面板一并收掉
    func remove(_ id: Int) {
        guard let removed = book.items.first(where: { $0.id == id }) else { return }
        lastRemoved = removed
        closeDatePicker()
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

    /// 面板的默认大小(ADR-0065 起是放得下看板的大面板;原 380×520 的小窗)
    static let size = NSSize(width: 760, height: 480)

    private func closeWindow() {
        guard let window else { return }
        self.window = nil
        window.onClose = nil // 程序关的(开关已经拨了):不再当成用户关的记一遍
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
    /// 屏幕坐标的窗框(「挑日期」小面板靠它摆在右沿)
    var frame: NSRect { get }
    /// 控制器接的「用户关了」回调(真窗口经 `windowWillClose` 转;程序关之前控制器先摘掉;测试直接叫 `closeByUser`)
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
    /// 位置记在用户默认值里(重启照旧;第 3 条:不另存)。ADR-0065 起换了名字:旧名下存的是 380 宽的小窗,带过来一开就是挤着的看板
    nonisolated static let autosaveName = "VelaTodoBoard"
    /// 关了(用户点的关闭键)→ 控制器记账(开关存盘)。由 `windowWillClose` 叫;
    /// 程序关之前控制器先把它摘掉(2026-12-31 真机反馈:原先在 `close()` 里摘,用户点关闭键走的也是 `close()`,
    /// 回调先被摘掉,开关就没记成关,菜单上的勾一直留着)
    var onClose: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 「定时」那一格的表单要打字:面板自己不成 key,挂在它上面的表单成。用户点开的才有,所以这里把 Vela 带到前台
    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        super.beginSheet(sheetWindow, completionHandler: handler)
        NSApp.activate(ignoringOtherApps: true)
        sheetWindow.makeKey()
    }
}

extension TodoPanelWindow: TodoPanelWindowing {
    func orderFront() {
        orderFrontRegardless() // 不夺焦:Vela 不切到前台
        DispatchQueue.main.async { self.invalidateShadow() }
    }

    /// 用户点的关闭:走系统的关闭流程,关了由 `windowWillClose` 报给控制器
    func closeByUser() {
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
        contentMinSize = NSSize(width: 520, height: 320) // 与 docs/design/todo-panel.md 承诺的最小尺寸一致(ADR-0065)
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

/// 「挑日期」小面板要会的事(测试给假件:开、关、选了日子三条都可断言;评审意见 3)
@MainActor
protocol DatePanelShowing: AnyObject {
    var isVisible: Bool { get }
    var frame: NSRect { get }
    /// 选了日子(鼠标点日历上的那天):写账由控制器做
    var onPick: (@MainActor (Date) -> Void)? { get set }
    /// 清除到期
    var onClear: (@MainActor () -> Void)? { get set }
    /// 摆到待办面板窗(anchor)的右沿
    func show(rightOf anchor: NSRect)
    func close()
}

/// 「挑日期」的小面板:无边框、不夺焦(`canBecomeKey / canBecomeMain` 都 false)、失焦不收——
/// 面板不夺焦(ADR-0056 第 2 条),所以不挂 NSPopover(它的内容窗要成为 key,点日历会把 Vela 顶到前台)。
/// 内容是鼠标可操作的 graphical DatePicker:点月箭头、点日子全程鼠标;选了日子经 `onPick` 回控制器写账
final class TodoDatePickerPanel: NSPanel {
    var onPick: (@MainActor (Date) -> Void)?
    var onClear: (@MainActor () -> Void)?
    private let initial: Date

    /// `initial` 是打开时草稿上的日子(那条的到期,没有就今天);回调由控制器在建好后接
    init(initial: Date) {
        self.initial = initial
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false // Vela 平时不在前台,小面板要一直看得见
        isReleasedWhenClosed = false
        level = .floating // 待办面板(.normal 或置顶一档)之上
        contentView = NSHostingView(rootView: TodoDatePickerPanelContent(initial: initial, panel: self))
    }
}

extension TodoDatePickerPanel: DatePanelShowing {
    /// 摆到待办面板窗(anchor)的右沿,垂直居中对齐,不越出屏幕可见框
    func show(rightOf anchor: NSRect) {
        var origin = NSPoint(x: anchor.maxX + 8, y: anchor.midY - frame.height / 2)
        if let visible = NSScreen.main?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - frame.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - frame.height - 8)
        }
        setFrameOrigin(origin)
        orderFrontRegardless() // 不夺焦
        DispatchQueue.main.async { self.invalidateShadow() }
    }
}

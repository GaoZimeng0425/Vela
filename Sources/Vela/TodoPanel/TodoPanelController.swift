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
    /// 「挑日期」的小面板与它的本地事件监视器(点小面板与待办面板之外即收)
    private let makeDatePanel: @MainActor (Date) -> any DatePanelShowing
    private var datePanel: (any DatePanelShowing)?
    private var datePanelMonitor: Any?
    /// 跟看板走的订阅(开着时才订:交接状态那一小字跟着卡的列走)
    private var boardWatching: Task<Void, Never>?

    /// 现在的账(视图读这个;`refresh()` 在账写盘、看板变化时重读)
    @Published private(set) var book = TodoBook()
    /// 最近一次删掉的条(撤销条;只显示最近一次,新删除替换;面板关掉即清,`deleted` 记录仍在账里)
    @Published var lastRemoved: TodoItem?
    /// 开着的表单(添加、编辑、列名);面板自己不成 key,表单成(同「定时」那一格)
    @Published var sheet: TodoSheet?
    /// 只看带这个标签的;nil 是全看
    @Published var tagFilter: String?
    /// 导入导出做完的一句话
    @Published var notice: String?
    /// 导出存到哪、导入读哪个(系统的存取面板;测试换成假的)
    var pickExportURL: @MainActor () -> URL? = TodoFilePanels.save
    var pickImportURL: @MainActor () -> URL? = TodoFilePanels.open
    /// 六种看法(看板 / 今天 / 全部 / 象限 / 复盘 / 已完成);面板关掉回「看板」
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
            sheet = nil
            tagFilter = nil
            notice = nil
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
        if let tag = tagFilter, !TodoTags.inUse(book).contains(tag) { tagFilter = nil } // 带它的都做完或删了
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

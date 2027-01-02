import AppKit
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Vela

/// 待办面板的窗口壳与面板改账(ADR-0056 验收 ①③④):假面板工厂照 `StatusPanelControllerTests`,
/// 不拉起真窗口;账用 `TestTempRoot` 的临时文件,不碰 `~/.vela`
@MainActor
@Suite("TodoPanelController", .timeLimit(.minutes(5)))
struct TodoPanelControllerTests {
    /// 假面板:记下配置与调用
    final class FakeWindow: TodoPanelWindowing {
        let size: NSSize
        private(set) var orderFrontCount = 0
        private(set) var closeCount = 0
        private(set) var closedByUserCount = 0
        var isVisible = false
        var level: NSWindow.Level = .normal
        var collectionBehavior: NSWindow.CollectionBehavior = []
        var contentView: NSView?
        var frame = NSRect(x: 500, y: 300, width: 380, height: 520)
        var onClose: (@MainActor () -> Void)?

        init(size: NSSize) { self.size = size }

        func orderFront() {
            orderFrontCount += 1
            isVisible = true
        }

        func close() {
            closeCount += 1
            isVisible = false
        }

        func closeByUser() {
            closedByUserCount += 1
            onClose?()
        }
    }

    /// 「交给 Vela」发进对话的那句(锁着写:面板改账的路径都可能碰它)
    private final class SentBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var values: [String] { lock.withLock { lines } }
        func send(_ line: String) { lock.withLock { lines.append(line) } }
    }

    /// 假「挑日期」小面板:记开、关与回调;`pick` / `clear` 模拟点日子、点清除
    final class FakeDatePanel: DatePanelShowing {
        private(set) var showCount = 0
        private(set) var closeCount = 0
        var isVisible = false
        var frame = NSRect(x: 900, y: 300, width: 300, height: 300)
        var onPick: (@MainActor (Date) -> Void)?
        var onClear: (@MainActor () -> Void)?

        func show(rightOf anchor: NSRect) {
            showCount += 1
            isVisible = true
            frame.origin.x = anchor.maxX + 8
        }

        func close() {
            closeCount += 1
            isVisible = false
        }

        func pick(_ date: Date) { onPick?(date) }

        func clear() { onClear?() }
    }

    /// 撤销放回之后补收尾的那几个待办编号
    private final class SettledBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [Int] = []
        var values: [Int] { lock.withLock { ids } }
        func add(_ id: Int) { lock.withLock { ids.append(id) } }
    }

    private struct Rig {
        let suite: String
        let controller: TodoPanelController
        let store: TodoFileStore
        let board: TaskLedger
        let windows: Box<[FakeWindow]>
        let datePanels: Box<[FakeDatePanel]>
        let sent: SentBox
        let settled: SettledBox
        let defaults: UserDefaults

        func cleanup() { defaults.removePersistentDomain(forName: suite) }
    }

    /// 组一套:临时文件的账、真看板、假面板工厂;开关记在独立的用户默认值里(默认关)
    private func rig(items: @escaping @Sendable (inout TodoBook) -> Void = { _ in }, open: Bool? = nil) throws -> Rig {
        let suite = TestTempRoot.suiteName("todoPanel")
        let defaults = try #require(UserDefaults(suiteName: suite))
        let url = TestTempRoot.url.appendingPathComponent("todos-panel-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        _ = try store.modify(items)
        let windows = Box<[FakeWindow]>([])
        let datePanels = Box<[FakeDatePanel]>([])
        let sent = SentBox()
        let settled = SettledBox()
        let board = TaskLedger()
        let settings = TodoPanelSettings(defaults: defaults)
        if let open { settings.setOpen(open) }
        let controller = TodoPanelController(
            store: store, board: board,
            handoffSend: { sent.send($0) },
            settleAfterRestore: { settled.add($0) },
            settings: settings,
            makeWindow: { size in
                let window = FakeWindow(size: size)
                windows.value.append(window)
                return window
            },
            makeDatePanel: { initial in
                let panel = FakeDatePanel()
                _ = initial // 假件不画日历;initial 的落账走 onPick
                datePanels.value.append(panel)
                return panel
            })
        // 与组装根同一条接线:账写一次盘就重读(ADR-0056 第 6 条)
        store.addCommitObserver { [weak controller] _ in Task { @MainActor in controller?.refresh() } }
        controller.refresh()
        return Rig(suite: suite, controller: controller, store: store, board: board, windows: windows,
                   datePanels: datePanels, sent: sent, settled: settled, defaults: defaults)
    }

    private final class Box<Value> { var value: Value; init(_ value: Value) { self.value = value } }

    private nonisolated func item(_ id: Int, title: String = "买牛奶", handoff: TodoHandoff? = nil,
                                  done: Date? = nil) -> TodoItem {
        TodoItem(id: id, title: title, note: "两盒", priority: .high, due: nil, dueHasTime: false,
                 createdAt: Date(timeIntervalSince1970: 1), completedAt: done, doToday: true, handoff: handoff)
    }

    @Test("两粒胶囊:点另一粒换格不关窗,再点同一粒收起;下次开回「待办」")
    func capsulesSwitchTabs() throws {
        let rig = try rig()
        defer { rig.cleanup() }
        rig.controller.toggle(.schedule)
        #expect(rig.controller.settings.isOpen && rig.controller.tab == .schedule)
        rig.controller.toggle(.todo)
        #expect(rig.controller.settings.isOpen && rig.controller.tab == .todo && rig.windows.value.count == 1)
        rig.controller.toggle(.schedule)
        rig.controller.toggle(.schedule)
        #expect(!rig.controller.settings.isOpen && rig.controller.tab == .todo)
    }

    @Test("默认关:没存过设置不自动开;开关拨了才建窗,关了窗就拆;再 apply 不重建窗")
    func closedByDefault() throws {
        let closed = try rig()
        defer { closed.cleanup() }
        #expect(!closed.controller.settings.isOpen)
        closed.controller.apply()
        #expect(closed.windows.value.isEmpty && !closed.controller.isWindowVisible)

        let opened = try rig(open: true)
        defer { opened.cleanup() }
        opened.controller.apply()
        #expect(opened.controller.isWindowVisible)
        #expect(opened.windows.value.count == 1 && opened.windows.value[0].orderFrontCount == 1)
        opened.controller.apply()
        #expect(opened.windows.value.count == 1 && opened.windows.value[0].orderFrontCount == 2) // 同一扇窗,再置前一次
        opened.controller.settings.setOpen(false)
        #expect(!opened.controller.isWindowVisible)
        #expect(opened.defaults.object(forKey: "vela.todoPanel.open") as? Bool == false) // 关窗记账
    }

    @Test("置顶层:置顶与对话窗口同一档(跨空间),不置顶回普通层")
    func pinnedLevel() throws {
        let rig = try rig(open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        #expect(rig.controller.windowLevel == .normal)
        rig.controller.settings.togglePin()
        #expect(rig.controller.windowLevel == ChatWindowController.pinnedLevel)
        #expect(rig.controller.windowCollectionBehavior?.contains(.canJoinAllSpaces) == true)
        rig.controller.settings.togglePin()
        #expect(rig.controller.windowLevel == .normal)
        #expect(rig.controller.windowCollectionBehavior?.isEmpty != false)
    }

    @Test("用户关窗:开关记账(下次启动不会自己开),撤销条清掉")
    func closeByUserBookkeeping() throws {
        let rig = try rig(items: { book in book.items = [item(1)] }, open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.remove(1)
        #expect(rig.controller.lastRemoved?.id == 1)
        rig.controller.closeByUser()
        #expect(rig.controller.settings.isOpen == false)
        #expect(rig.defaults.object(forKey: "vela.todoPanel.open") as? Bool == false)
        #expect(rig.controller.lastRemoved == nil) // 面板关掉即清(第 7 条)
    }

    @Test("点圈勾掉、再点重开;改优先级、「今天做」、到期,都是程序直接改账(ADR-0056 第 6 条)")
    func panelEdits() throws {
        let rig = try rig(items: { book in book.items = [item(5)] })
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.toggleDone(5)
        #expect(rig.store.read().items.first { $0.id == 5 }?.isDone == true)
        #expect(rig.controller.book.items.first { $0.id == 5 }?.isDone == true) // 写盘广播刷新接上了
        rig.controller.toggleDone(5)
        #expect(rig.store.read().items.first { $0.id == 5 }?.isDone == false)
        rig.controller.setPriority(5, .low)
        #expect(rig.store.read().items.first { $0.id == 5 }?.priority == .low)
        rig.controller.setPriority(5, nil)
        #expect(rig.store.read().items.first { $0.id == 5 }?.priority == nil)
        rig.controller.setDoToday(5, false)
        #expect(rig.store.read().items.first { $0.id == 5 }?.doToday == false)
        let due = Calendar.current.date(byAdding: .day, value: 3, to: Calendar.current.startOfDay(for: Date()))!
        rig.controller.setDueDate(5, due)
        #expect(rig.store.read().items.first { $0.id == 5 }?.due == due)
        #expect(rig.store.read().items.first { $0.id == 5 }?.dueHasTime == false) // 面板改的只有日期
    }

    @Test("删除与撤销:原条整条放回、编号不变、不发新号;新删除替换撤销条;放回后补一次收尾")
    func removeAndUndo() throws {
        let rig = try rig(items: { book in
            book.items = [item(5), item(6, title: "还书")]
            book.nextID = 7
        })
        defer { rig.cleanup() }
        rig.controller.remove(5)
        #expect(rig.controller.lastRemoved?.id == 5)
        #expect(rig.store.read().items.map(\.id) == [6])
        #expect(rig.store.read().deleted.first?.item.id == 5)
        rig.controller.remove(6) // 新删除替换撤销条
        #expect(rig.controller.lastRemoved?.id == 6)
        rig.controller.undoRemove()
        let book = rig.store.read()
        #expect(book.items.map(\.id) == [6]) // 撤销的是最近一次删除:6 原条放回(编号不变,第 7 条)
        #expect(book.deleted.count == 1 && book.deleted.first?.item.id == 5) // 5 仍在删掉的里面,可再恢复
        #expect(rig.controller.lastRemoved == nil)
        #expect(rig.settled.values == [6]) // 放回那一刻补收尾(看板上没这件,协调器查一眼就过)
        #expect(book.nextID == 7) // 编号不发新的
    }

    @Test("交给 Vela:发的是那句固定话(带编号与标题)")
    func handoffSendsSentence() throws {
        let rig = try rig(items: { book in book.items = [item(5)] })
        defer { rig.cleanup() }
        rig.controller.handOff(5)
        #expect(rig.sent.values == ["把待办 t5 交给 Vela 办:买牛奶"])
    }

    @Test("交接状态:跟着看板的列写「已交给 Vela · t-x(进行中)」,没办成写「没办成」;勾掉的不出")
    func handoffStatusLine() throws {
        let open = TodoHandoff(taskID: "t-run", dispatchedAt: Date(timeIntervalSince1970: 1), outcome: nil, settledAt: nil)
        let ended = TodoHandoff(taskID: "t-end", dispatchedAt: Date(timeIntervalSince1970: 1),
                                outcome: .failed, settledAt: Date(timeIntervalSince1970: 2))
        let rig = try rig(items: { book in
            book.items = [item(5, handoff: open), item(6, handoff: ended),
                          item(7, handoff: open, done: Date(timeIntervalSince1970: 3))]
        })
        defer { rig.cleanup() }
        try rig.board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-run", source: "main",
                                           recordedAt: 1, body: try JSONEncoder().encode(["instruction": "在办"])))
        try rig.board.apply(TaskBoardEvent(seq: 2, type: "task.desktop", subject: "t-end", source: "main",
                                           recordedAt: 1, body: try JSONEncoder().encode(["instruction": "旧的"])))
        try rig.board.apply(TaskBoardEvent(seq: 3, type: "task.progress", subject: "t-run", source: "desktop",
                                           recordedAt: 2, body: try JSONEncoder().encode(["phase": "start"])))
        let items = rig.controller.book.items
        #expect(rig.controller.handoffStatus(of: items[0]) == "已交给 Vela · t-run(进行中)")
        #expect(rig.controller.handoffStatus(of: items[1]) == "已交给 Vela · t-end(没办成)")
        #expect(rig.controller.handoffStatus(of: items[2]) == nil) // 已勾掉的不出
        #expect(rig.controller.isHandingOff(items[0])) // 开着交接:「⋯」里那一项变灰的依据(第 12 条)
        #expect(!rig.controller.isHandingOff(items[1]))
    }

    // MARK: - 「挑日期」的小面板(评审意见 3)与关掉回「今天」(评审建议 4)

    @Test("编辑表单开着时那条被删:保存说明原因,不悄悄丢")
    func saveAfterRemoval() throws {
        let rig = try rig(items: { book in book.items = [item(1)] }, open: true)
        defer { rig.cleanup() }
        rig.controller.requestEdit(1)
        guard case .item(let id, let draft) = try #require(rig.controller.sheet) else { return }
        _ = try rig.store.modify { $0.remove(1, at: Date()) }
        #expect(rig.controller.save(draft, id: id, opened: draft) != nil)
        #expect(rig.controller.sheet != nil)
    }

    @Test("关掉再开回「看板」的看法")
    func viewResetsOnClose() throws {
        let rig = try rig(open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.view = .done
        rig.controller.settings.setOpen(false)
        rig.controller.settings.setOpen(true)
        #expect(rig.controller.view == .board)
    }

    @Test("看板:拖进「已完成」= 勾掉,拖回一列 = 重开并换列;删列后里面的待办在第一列(ADR-0065)")
    func boardMovesAndColumns() throws {
        let rig = try rig(items: { book in
            book.items = [item(1), item(2, title: "交房租"), item(3, title: "旧的", done: Date(timeIntervalSince1970: 5))]
        }, open: true)
        defer { rig.cleanup() }
        let controller = rig.controller
        let inbox = try #require(controller.boardColumns.first { $0.name == "收件箱" })
        let doing = try #require(controller.boardColumns.first { $0.name == "进行中" })
        let done = try #require(controller.boardColumns.first { $0.isDone })
        #expect(inbox.items.map(\.id) == [1, 2]) // 没填列 = 第一列;做完的不在用户列里
        #expect(done.items.map(\.id) == [3])

        controller.move(2, to: doing)
        #expect(rig.store.read().items.first { $0.id == 2 }?.columnID == doing.column?.id)
        controller.move(1, to: done)
        #expect(rig.store.read().items.first { $0.id == 1 }?.isDone == true) // 拖进「已完成」= 勾掉
        #expect(controller.boardColumns.first { $0.isDone }?.items.map(\.id) == [1, 3]) // 按完成时刻倒序
        controller.move(1, to: inbox) // 拖回:重开,回这一列
        let back = try #require(rig.store.read().items.first { $0.id == 1 })
        #expect(!back.isDone && back.columnID == inbox.column?.id)
        #expect(controller.boardColumns.first { $0.isDone }?.items.map(\.id) == [3])

        // 删「进行中」:里面的 2 回第一列;只剩一列时账不动
        let doingColumn = try #require(doing.column)
        let inboxColumn = try #require(inbox.column)
        controller.removeColumn(doingColumn)
        #expect(rig.store.read().columns.map(\.name) == ["收件箱"])
        #expect(rig.store.read().items.first { $0.id == 2 }.flatMap(rig.store.read().column(of:))?.name == "收件箱")
        controller.removeColumn(inboxColumn)
        #expect(rig.store.read().columns.count == 1)
    }

    @Test("挑日期:选了日子 → 写账 → 关窗;清除到期 → 清账 → 关窗")
    func datePanelPickWritesAndCloses() throws {
        let rig = try rig(items: { book in book.items = [item(5)] }, open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.openDatePicker(for: 5)
        #expect(rig.controller.isDatePickerVisible)
        let panel = try #require(rig.datePanels.value.last)
        #expect(panel.showCount == 1)
        #expect(panel.frame.origin.x == FakeWindow(size: .zero).frame.maxX + 8) // 摆在待办面板窗右沿
        let due = Calendar.current.date(byAdding: .day, value: 4, to: Calendar.current.startOfDay(for: Date()))!
        panel.pick(due)
        #expect(rig.store.read().items.first { $0.id == 5 }?.due == due) // 写账
        #expect(rig.controller.isDatePickerVisible == false) // 关窗
        #expect(panel.closeCount >= 1)

        // 清除到期:清账、关窗
        rig.controller.openDatePicker(for: 5)
        let second = try #require(rig.datePanels.value.last)
        #expect(second !== panel)
        second.clear()
        #expect(rig.store.read().items.first { $0.id == 5 }?.due == nil)
        #expect(rig.controller.isDatePickerVisible == false)
    }

    @Test("挑日期:点小面板与待办面板之外 → 关窗、不写账;点两扇窗里不关")
    func datePanelOutsideClickCloses() throws {
        let rig = try rig(items: { book in book.items = [item(5)] }, open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.openDatePicker(for: 5)
        let panel = try #require(rig.datePanels.value.last)
        // 小面板 frame(右沿)之内:不关
        let insideDatePanel = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        rig.controller.outsideClick(at: insideDatePanel)
        #expect(rig.controller.isDatePickerVisible)
        // 待办面板窗之内:不关
        let insidePanel = NSPoint(x: 600, y: 400)
        rig.controller.outsideClick(at: insidePanel)
        #expect(rig.controller.isDatePickerVisible)
        // 之外:关窗、不写账
        rig.controller.outsideClick(at: NSPoint(x: 0, y: 0))
        #expect(rig.controller.isDatePickerVisible == false)
        #expect(rig.store.read().items.first { $0.id == 5 }?.due == nil)
        // 再点外面:没有开着的小面板,无事
        rig.controller.outsideClick(at: NSPoint(x: 0, y: 0))
    }

    @Test("面板关掉、删除出撤销条:小面板跟着关")
    func datePanelClosesWithPanelAndRemove() throws {
        let rig = try rig(items: { book in book.items = [item(5), item(6, title: "还书")] }, open: true)
        defer { rig.cleanup() }
        rig.controller.apply()
        rig.controller.openDatePicker(for: 5)
        #expect(rig.controller.isDatePickerVisible)
        // 面板关掉:小面板跟着关
        rig.controller.settings.setOpen(false)
        #expect(rig.controller.isDatePickerVisible == false)
        // 再开,删除(撤销条出现):小面板跟着关
        rig.controller.settings.setOpen(true)
        rig.controller.openDatePicker(for: 5)
        #expect(rig.controller.isDatePickerVisible)
        rig.controller.remove(5)
        #expect(rig.controller.isDatePickerVisible == false)
        #expect(rig.controller.lastRemoved?.id == 5)
    }

    @Test("用户点外框上的关闭键(真窗口,走系统的关闭流程):面板关了,开关跟着关——菜单上的勾不留着")
    func closeButtonClosesSwitch() throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("todoPanelWindow")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TodoPanelSettings(defaults: defaults)
        let windows = Box<[TodoPanelWindow]>([])
        let controller = TodoPanelController(
            store: TodoFileStore(url: TestTempRoot.url.appendingPathComponent("todos-close-\(UUID().uuidString).json")),
            board: TaskLedger(), handoffSend: { _ in }, settleAfterRestore: { _ in }, settings: settings,
            makeWindow: { size in
                // 位置的自动保存名是生产名:测试里不存
                let window = TodoPanelWindow(size: size, autosave: nil)
                windows.value.append(window)
                return window
            })
        settings.setOpen(true)
        controller.apply()
        let window = try #require(windows.value.first)
        #expect(controller.isWindowVisible)
        try #require(window.standardWindowButton(.closeButton)).performClick(nil)
        #expect(settings.isOpen == false)
        #expect(defaults.object(forKey: "vela.todoPanel.open") as? Bool == false)
        #expect(!window.isVisible)
        // 之后再开是一扇新窗:旧的关了就放下了,不会对着它再置前
        settings.setOpen(true)
        #expect(windows.value.count == 2 && windows.value.last?.isVisible == true)
    }
}

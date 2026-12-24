import AppKit
import Combine
import Session
import StatusSurface
import SwiftUI

/// 任务面板的窗口(菜单栏「任务面板」开关、换样式):
/// - 列表 / 分列:一扇窗口装全部任务;关掉它 = 任务面板关了(任务照跑)。
/// - 浮窗:每件没结束的任务一扇小窗;结束了留着让人看结局,用户关掉哪扇就不再为那件任务开(这次进程内)。
/// 窗口都是不夺焦的面板:点按钮不把 Vela 切到前台——干活 Agent 可能正在操作前台应用。
/// 能拖(整块背景)、能置顶(同对话窗口的层级)、能关;停止在每张卡上,与关闭是两回事。
@MainActor
final class TaskPanelController: NSObject, NSWindowDelegate {
    let settings: TaskPanelSettings
    private let feed: ChatFeed
    private let actions: ChatTaskActions
    private var mainWindow: NSPanel?
    private var mainStyle: TaskPanelStyle?
    private var floating: [String: NSPanel] = [:]
    /// 浮窗占的位置格(关掉中间一扇,新开的补进空出来的格,不与现有的叠在一起)
    private var floatingSlots: [String: Int] = [:]
    /// 上一次摆好时是不是「开着的浮窗样式」:从别的状态切进来算一次显式重开,清掉关过的记录
    private var wasFloatingOpen = false
    /// 给浮窗定的大小(开合的途中,窗口此刻还没到)
    private var floatingSizes: [String: NSSize] = [:]
    /// 浮窗的高度正在变的动画有几条
    private var fitting: [String: Int] = [:]
    /// 用户自己拉过大小的浮窗:照他的,不再跟内容改高度
    private var handSized: Set<String> = []
    /// 浮窗样式下用户关掉的任务(不再为它开窗)
    private var dismissed: Set<String> = []
    private var watching: AnyCancellable?
    /// 自己关窗时不当成用户关的
    private var closingInternally = false

    init(feed: ChatFeed, actions: ChatTaskActions, defaults: UserDefaults = .standard) {
        self.feed = feed
        self.actions = actions
        self.settings = TaskPanelSettings(defaults: defaults)
        super.init()
        settings.onChange = { [weak self] in self?.apply() }
    }

    /// 按开关把窗口摆成该有的样子(启动时调一次:上次开着就开)
    func apply() {
        let floatingOpen = settings.isOpen && settings.style == .floating
        if floatingOpen && !wasFloatingOpen { dismissed.removeAll() } // 重新打开 = 再给我看一遍
        wasFloatingOpen = floatingOpen
        guard settings.isOpen else {
            watching = nil
            closeMain()
            closeFloating(Set(floating.keys))
            return
        }
        switch settings.style {
        case .list, .columns:
            watching = nil
            closeFloating(Set(floating.keys))
            showMain(settings.style)
        case .floating:
            closeMain()
            if watching == nil {
                // 看板一变就对一遍(@Published 在赋值前发,放到下一轮主线程再读)
                watching = feed.$tasks.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncFloating() }
            }
            syncFloating()
        }
        applyLevel()
    }

    /// 测试用:现在开着哪些窗口、主窗口的层级;模拟用户点外框上的关闭
    var openFloatingIDs: Set<String> { Set(floating.keys) }
    var isMainVisible: Bool { mainWindow?.isVisible ?? false }
    var mainLevel: NSWindow.Level? { mainWindow?.level }
    var listWindow: NSWindow? { mainWindow }
    func floatingWindow(_ taskID: String) -> NSWindow? { floating[taskID] }
    func floatingTitle(_ taskID: String) -> String? { floating[taskID]?.title }
    func closeMainByUser() { mainWindow?.performClose(nil) }
    func closeFloatingByUser(_ taskID: String) { floating[taskID]?.performClose(nil) }

    // MARK: - 列表 / 分列

    private func showMain(_ style: TaskPanelStyle) {
        if let window = mainWindow, mainStyle == style { // 已经开着同一种样式:不重建内容(保住滚动位置与展开状态)
            show(window)
            return
        }
        closeMain()
        let window = makePanel(
            size: style == .columns ? NSSize(width: 820, height: 420) : NSSize(width: 380, height: 520),
            autosave: "VelaTaskPanel.\(style.rawValue)")
        let minSize = style == .columns ? NSSize(width: 520, height: 326) : NSSize(width: 300, height: 286)
        window.contentView = FirstClickHostingView(rootView: CardWindowRoot(in: window, minSize: minSize) {
            TaskPanelChrome(title: "任务面板 · \(style.title)", settings: settings) {
                if style == .columns {
                    TaskColumnsPanel(feed: feed, actions: actions)
                } else {
                    TaskListPanel(feed: feed, actions: actions)
                }
            }
        })
        mainWindow = window
        mainStyle = style
        show(window)
    }

    private func closeMain() {
        guard let window = mainWindow else { return }
        mainWindow = nil
        mainStyle = nil
        closeInternally(window)
    }

    // MARK: - 浮窗

    private func syncFloating() {
        guard settings.isOpen, settings.style == .floating else { return }
        let want = TaskPanelLayout.floatingIDs(Array(feed.tasks.values), open: Set(floating.keys), dismissed: dismissed)
        closeFloating(Set(floating.keys).subtracting(want))
        for taskID in want.subtracting(floating.keys).sorted() {
            let window = makePanel(size: Self.floatingSize, autosave: nil)
            let entry = feed.tasks[taskID]
            let title = entry.map(TaskPanelLayout.title) ?? "任务"
            window.title = title // 标题栏藏着,给读屏与窗口列表认
            window.contentView = FirstClickHostingView(rootView: CardWindowRoot(in: window, minSize: NSSize(width: 260, height: 106)) {
                TaskFloatingWindow(
                    title: title, hint: entry?.instruction, settings: settings, feed: feed, taskID: taskID, actions: actions,
                    // 正在排版,改窗口大小放到排完之后
                    onFit: { [weak self] height in DispatchQueue.main.async { self?.fitFloating(taskID, to: height) } }
                )
            })
            let slot = (0...).first { !Set(floatingSlots.values).contains($0) } ?? 0
            window.setFrameOrigin(Self.floatingOrigin(index: slot, size: Self.floatingSize))
            floating[taskID] = window
            floatingSlots[taskID] = slot
            show(window)
        }
        applyLevel()
    }

    /// 浮窗的高度跟内容走:步骤少不留大片空白,到上限(floatingSize 的高,也是排位置时一格的高,所以不会叠到下一扇)为止在窗里滚。
    /// 点开、收起一步引起的,与内容同一条曲线、同样长短地变(内容一开始就报来最后的高度);新来的步骤直接到位
    private func fitFloating(_ taskID: String, to height: CGFloat) {
        // 系统把带动画的改大小也算成拉伸:自己在变的不算用户在拉
        guard let window = floating[taskID], !handSized.contains(taskID), !window.inLiveResize || fitting[taskID] != nil else { return }
        let fitted = min(height.rounded(.up), Self.floatingSize.height)
        guard fitted != floatingSizes[taskID]?.height ?? window.frame.height else { return }
        let frame = TaskPanelLayout.fitted(window.frame, height: fitted, visible: window.screen?.visibleFrame)
        floatingSizes[taskID] = frame.size
        guard Disclosure.isMoving else {
            window.setFrame(frame, display: true)
            window.invalidateShadow() // 透明窗口的阴影照画出来的轮廓算,大小变了要重算
            return
        }
        fitting[taskID, default: 0] += 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = DesignTokens.Motion.stateChangeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self, weak window] in
            MainActor.assumeIsolated {
                window?.invalidateShadow()
                self?.fitting[taskID] = self?.fitting[taskID].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
        }
    }

    private func closeFloating(_ ids: Set<String>) {
        for id in ids {
            guard let window = floating.removeValue(forKey: id) else { continue }
            floatingSlots[id] = nil
            floatingSizes[id] = nil
            handSized.remove(id)
            closeInternally(window)
        }
    }

    static let floatingSize = NSSize(width: 320, height: 260)

    /// 浮窗从主屏右上角往下排,排满一列换到左边一列
    static func floatingOrigin(index: Int, size: NSSize) -> NSPoint {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let perColumn = max(1, Int((frame.height - 20) / (size.height + 12)))
        let column = index / perColumn
        let row = index % perColumn
        return NSPoint(x: frame.maxX - 20 - CGFloat(column + 1) * size.width - CGFloat(column) * 12,
                       y: frame.maxY - 20 - CGFloat(row + 1) * size.height - CGFloat(row) * 12)
    }

    // MARK: - 窗口

    private func makePanel(size: NSSize, autosave: String?) -> NSPanel {
        let panel = TaskPanelWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        CardWindowKeys.install(in: panel)
        panel.standardWindowButton(.closeButton)?.toolTip = "关闭(任务照跑;要停任务点卡上的停止)"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false // Vela 平时不在前台,面板要一直看得见
        panel.becomesKeyOnlyIfNeeded = true
        panel.allowsToolTipsWhenApplicationIsInactive = true // 截断的标题与说明靠悬停看全,Vela 平时不在前台
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        if let autosave {
            if !panel.setFrameUsingName(autosave) { panel.center() }
            panel.setFrameAutosaveName(autosave)
        }
        return panel
    }

    private func show(_ window: NSPanel) {
        window.orderFrontRegardless()
        DispatchQueue.main.async { window.invalidateShadow() }
    }

    private func closeInternally(_ window: NSWindow) {
        closingInternally = true
        window.close()
        closingInternally = false
    }

    /// 置顶:与对话窗口同一个层级(比状态浮窗低一级,字幕与放行卡不被挡)
    private func applyLevel() {
        let pinned = settings.isPinned
        for window in [mainWindow].compactMap({ $0 }) + Array(floating.values) {
            window.level = pinned ? ChatWindowController.pinnedLevel : .normal
            window.collectionBehavior = pinned ? ChatWindowController.pinnedBehavior : []
        }
    }

    /// 用户拉过大小的浮窗,往后照他的。高度跟着内容动画地变,系统也发这个通知:正在变、或停在自己定的大小上的,不是用户拉的
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let id = floating.first(where: { $0.value === window })?.key,
              fitting[id] == nil, window.frame.size != floatingSizes[id] else { return }
        handSized.insert(id)
    }

    /// 用户关的:主窗口 = 任务面板关了;浮窗 = 不再为这件任务开
    func windowWillClose(_ notification: Notification) {
        guard !closingInternally, let window = notification.object as? NSWindow else { return }
        if window === mainWindow {
            mainWindow = nil
            mainStyle = nil
            settings.setOpen(false)
        } else if let id = floating.first(where: { $0.value === window })?.key {
            floating[id] = nil
            floatingSlots[id] = nil
            floatingSizes[id] = nil
            handSized.remove(id)
            dismissed.insert(id)
        }
    }
}

/// 任务面板的窗口:绝不成为 key / main(与状态浮窗同一条坑:NSPanel 即便不激活应用,默认仍可成为 key)。
/// 否则用户点过面板后,干活 Agent 模拟的按键可能落进面板,而不是它正在操作的前台应用。
/// 代价:卡上的文字不能选中复制(完整结论在对话窗口里照样能选)
final class TaskPanelWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 不成 key 的窗口第一下点击默认被吞(停止键要点两次):放行首击
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

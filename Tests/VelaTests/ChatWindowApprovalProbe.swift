import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 审批卡几套测试共用的道具:一扇接着放行中心的对话窗口,照用户的样子看(读屏看得到的件与位置)、点、按键。
/// 看一眼要布局整扇窗、走一遍无障碍树,都占着主线程:用它的几套测试各自逐条跑(.serialized),
/// 不然十几扇窗一起看,同一个进程里别的测试排不上主线程,它们 5 秒的等待会等满
@MainActor
final class ChatWindowApprovalProbe {
    /// 窗口里读屏看得到的一件东西;位置的原点在窗口左上角
    struct Item {
        let text: String
        let frame: CGRect
        let isEnabled: Bool
        /// 读屏念的值(选择器当前选的是什么);没有就是 nil
        var value: String?
        /// 读屏看到的这一件本身(要给它发读屏动作时用)
        var element: NSObject?
    }

    /// 等一件事最多多久:别的窗口测试同时在跑、机器又忙时,主线程要排十来秒的队(同 ComposerCommandWiringTests)
    static let patience: Duration = TestWaits.standardLimit

    let approvals: TaskCardApprover
    let permissions: PermissionOptions
    let controller: ChatWindowController
    let window: NSWindow
    private var asking: [Task<Approval, Never>] = []

    init(approvals: TaskCardApprover, permissions: PermissionOptions, controller: ChatWindowController, window: NSWindow) {
        self.approvals = approvals
        self.permissions = permissions
        self.controller = controller
        self.window = window
    }

    /// 开着几扇。SwiftUI 要应用说「有读屏在用」才建无障碍树,量位置、找按钮都靠它;都关了就收回这句话
    private static var openCount = 0 {
        didSet { NSApplication.shared.setValue(openCount > 0, forKey: "accessibilityEnhancedUserInterface") }
    }

    /// 开一扇窗,用完把还挂着的放行都停掉
    static func run(feed: ChatFeed = ChatFeed(), size: NSSize = NSSize(width: 440, height: 580), timeout: Duration = .seconds(1_800),
                    voice: ChatVoiceInput? = nil, modelInfo: ComposerModelInfo? = nil,
                    onSend: @escaping (String, [InputAttachment], DraftPointingBatch?) -> Void = { _, _, _ in },
                    stepDetail: @escaping @Sendable (String, String) async -> TaskStepRecord? = { _, _ in nil },
                    pointing: PointingController? = nil, nextOwner: @escaping @MainActor () -> UInt64 = { 0 },
                    _ body: @MainActor (ChatWindowApprovalProbe) async throws -> Void) async throws {
        openCount += 1
        defer { openCount -= 1 }
        let approvals = TaskCardApprover(timeout: timeout)
        let permissions = PermissionOptions(state: PermissionState())
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: stepDetail)
        try await ChatWindowFixture.withWindow(feed: feed, size: size, permissions: permissions, voice: voice,
                                               taskActions: actions, modelInfo: modelInfo, onSend: onSend,
                                               store: ChatWindowFixture.sandboxStore(), pointing: pointing, nextOwner: nextOwner) { controller, window in
            // 没排进屏幕的窗口不把鼠标事件交给 SwiftUI 的按钮:全透明地排在最后面,用户看不见、也点不到
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            // 设置窗口按「看得见的那扇对话窗口」定层级(SettingsWindow.raise),认的是窗口的代理:摘掉,别让并行跑的置顶测试认到这扇
            window.delegate = nil
            window.orderBack(nil)
            let probe = ChatWindowApprovalProbe(approvals: approvals, permissions: permissions, controller: controller, window: window)
            defer { probe.asking.forEach { $0.cancel() } }
            try await body(probe)
        }
    }

    /// 一件任务来问放行,等它挂出来
    @discardableResult
    func ask(_ taskID: String, _ reason: String = "执行命令?\ngit status -s", scope: String? = "普通命令") async -> Task<Approval, Never> {
        let count = approvals.pending.count
        let rule = scope.map { AlwaysRule(key: "script", scope: $0) }
        let task = Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: rule) }
        asking.append(task)
        _ = await TestWaits.untilOnMain(within: Self.patience) { approvals.pending.count > count }
        return task
    }

    /// 这次放行问到的答案
    func answer(_ task: Task<Approval, Never>, sourceLocation: SourceLocation = #_sourceLocation) async -> Approval? {
        await TestWaits.value(task, within: Self.patience, sourceLocation: sourceLocation)
    }

    // MARK: - 看

    /// 把刚变的状态当场画出来,不让出主线程:这中间没有时间流逝
    func refresh() { window.contentView?.layoutSubtreeIfNeeded() }

    /// 布局一遍再看条件,直到成立
    @discardableResult
    func settles(sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async -> Bool {
        await TestWaits.untilOnMain(within: Self.patience, every: .milliseconds(50), sourceLocation: sourceLocation) {
            refresh()
            return condition()
        }
    }

    var items: [Item] { Self.items(in: window) }

    /// 不是对话窗口的窗(任务小窗)也照读屏的样子看
    static func reading<T>(_ body: @MainActor () async throws -> T) async rethrows -> T {
        openCount += 1
        defer { openCount -= 1 }
        return try await body()
    }

    static func items(in window: NSWindow) -> [Item] {
        guard let root = window.contentView else { return [] }
        var found: [Item] = []
        func walk(_ element: Any, depth: Int) {
            guard depth < 60, let element = element as? NSObject else { return }
            // SwiftUI 的件不声明 NSAccessibilityProtocol,只是答得上这几个方法
            func read(_ key: String) -> Any? { element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil }
            let screen = (read("accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            let inWindow = window.convertFromScreen(screen)
            let frame = CGRect(x: inWindow.minX, y: root.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
            let texts = ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"].map { read($0) as? String }
            if let text = texts.compactMap(\.self).first(where: { !$0.isEmpty }) {
                let enabled = element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) ? element.value(forKey: "accessibilityEnabled") : nil
                found.append(Item(text: text, frame: frame, isEnabled: enabled as? Bool ?? false, value: texts[1], element: element))
            }
            (read("accessibilityChildren") as? [Any])?.forEach { walk($0, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    func item(_ text: String) -> Item? { items.first { $0.text == text } }

    /// 念出来以这一段开头的那一件(模型下拉单的行念「模型名,视觉」,后面还可能有供应商)
    func item(startingWith text: String) -> Item? { items.first { $0.text.hasPrefix(text) } }

    /// 审批卡在窗口里的位置(没出就是 nil)
    var cover: CGRect? { item("审批卡")?.frame }

    /// 文字里带着这一段的那一件在窗口里的位置(没排出来就是 nil)。指示条那一列念的是「跳到:那句话」,不算
    func frame(containing text: String) -> CGRect? { items.first { $0.text.contains(text) && !$0.text.hasPrefix("跳到:") }?.frame }

    /// 消息列表:窗口里最高的那个滚动视图
    var list: NSScrollView? { ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view }

    /// 审批卡里的滚动视图与它们看得见的范围
    var coverScrollViews: [(view: NSScrollView, frame: CGRect)] {
        guard let cover else { return [] }
        return ChatWindowFixture.scrollViews(in: window).filter { $0.view !== list && !($0.view.documentView is NSTextView) && cover.intersects($0.frame) }
    }

    /// 视图整个的上沿、下沿在窗口里的位置(原点在左上角),不管有没有被裁掉
    func edges(of view: NSView) -> (top: CGFloat, bottom: CGFloat) {
        let frame = view.convert(view.bounds, to: nil)
        let height = window.contentView?.bounds.height ?? 0
        return (height - frame.maxY, height - frame.minY)
    }

    var inputView: NSTextView? {
        ChatWindowFixture.scrollViews(in: window).lazy.compactMap { $0.view.documentView as? NSTextView }.first
    }

    /// 输入卡片画出来有多实(1 = 照常,0 = 看不见):输入框连同外面各层的不透明度乘起来
    var composerOpacity: CGFloat {
        guard let inputView else { return 0 }
        var opacity: CGFloat = 1
        var layer: CALayer? = inputView.layer ?? inputView.enclosingScrollView?.layer
        while let current = layer {
            opacity *= current.isHidden ? 0 : CGFloat(current.opacity)
            layer = current.superlayer
        }
        return opacity
    }

    // MARK: - 动手

    /// 鼠标在按钮正中点一下(按下、抬起),不等结果
    func click(_ item: Item) { Self.click(item, in: window) }

    /// 给这一件发读屏的「增」「减」(可调节的控件,如滑块);回它接没接。测试窗口里手势不接合成的点击,读屏动作接
    @discardableResult
    func adjust(_ item: Item, up: Bool) -> Bool {
        guard let element = item.element else { return false }
        return NSApp.sendAction(NSSelectorFromString(up ? "accessibilityPerformIncrement" : "accessibilityPerformDecrement"), to: element, from: nil)
    }

    static func click(_ item: Item, in window: NSWindow) {
        guard let root = window.contentView else { return }
        click(at: NSPoint(x: item.frame.midX, y: root.bounds.height - item.frame.midY), in: window)
    }

    static func click(at point: NSPoint, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            window.sendEvent(event)
        }
    }

    /// 一下滚到头,停在用户自己滚得到的最远处。滚轮事件在这扇全透明的窗口里不推进(系统按屏幕刷新一拍拍滚,它不上屏)
    func scroll(_ scroll: NSScrollView, to end: NSRectEdge) {
        let clip = scroll.contentView
        let far = NSRect(origin: NSPoint(x: clip.bounds.minX, y: end == .minY ? -100_000 : 100_000), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(far).origin)
        scroll.reflectScrolledClipView(clip)
        refresh()
    }

    /// 等按钮接点击、位置也不再动了(前一处开合走完)再点
    func clickWhenReady(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await clickWhenReady(sourceLocation: sourceLocation) { $0.text == text }
    }

    /// 同上,挑念出来以这一段开头的(模型下拉单的行)
    func clickWhenReady(startingWith text: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await clickWhenReady(sourceLocation: sourceLocation) { $0.text.hasPrefix(text) }
    }

    private func clickWhenReady(sourceLocation: SourceLocation, matching: (Item) -> Bool) async throws {
        // 连着几眼按钮的位置与列表的内容高都没变,才算停稳
        var looks: [CGRect] = []
        await settles(sourceLocation: sourceLocation) {
            guard let now = items.first(where: matching), now.isEnabled else { return false }
            looks.append(CGRect(origin: now.frame.origin, size: CGSize(width: now.frame.width, height: list?.documentView?.frame.height ?? 0)))
            return looks.count >= 4 && Set(looks.suffix(4).map(\.debugDescription)).count == 1
        }
        let found = items.first(where: matching)
        click(try #require(found, sourceLocation: sourceLocation))
    }

    enum Key: UInt16 {
        case enter = 36, tab = 48, space = 49, keypadEnter = 76

        var characters: String {
            switch self {
            case .enter: "\r"
            case .tab: "\t"
            case .space: " "
            case .keypadEnter: "\u{3}"
            }
        }
    }

    func press(_ key: Key) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: key.characters,
                                               charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.rawValue) else { continue }
            window.sendEvent(event)
        }
    }
}

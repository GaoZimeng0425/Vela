import AppKit
import Session
import SwiftUI

/// 对话窗口(ADR-0021):普通 AppKit 窗口承载 SwiftUI 内容——全局热键在视图层之外触发,要能随时开关。
/// 窗口开着时应用临时切为普通应用(拿得到键盘);所有窗口都关了再切回菜单栏应用(`AppWindows`)。
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    private let feed: ChatFeed
    private let onSend: (String) -> Void
    private let voice: ChatVoiceInput
    private var window: NSWindow?
    /// 草稿(发送失败时还回输入框)
    let input = ChatInputModel()

    private let taskActions: ChatTaskActions
    /// 输入框下方的权限档菜单(ADR-0025);nil = 不出
    private let permissions: PermissionOptions?
    /// 置顶开关(ADR-0021 第 7 条):卡片右上角的置顶按钮切换它,层级由这里的回调落到窗口上
    let pin: ChatPinModel
    /// 输入框的「/ 与 $ 命令弹窗」:置顶在这里接,其余命令由组装根经 `commands` 接
    let composerMenu: ComposerMenuModel
    /// 各轮计时的共享对象(ADR-0036):窗口与远程适配器读同一份;没接(测试)就自己造一份不看着列表的
    let clocks: TurnClockMonitor

    init(feed: ChatFeed, voice: ChatVoiceInput, clocks: TurnClockMonitor? = nil, permissions: PermissionOptions? = nil,
         taskActions: ChatTaskActions = .inert, pinDefaults: UserDefaults = .standard,
         commands: ComposerCommandActions = .inert, onSend: @escaping (String) -> Void) {
        self.feed = feed
        self.voice = voice
        self.clocks = clocks ?? TurnClockMonitor()
        self.permissions = permissions
        self.taskActions = taskActions
        self.pin = ChatPinModel(defaults: pinDefaults) // 自己造:一个开关只归这一扇窗口
        self.onSend = onSend
        self.composerMenu = ComposerMenuModel(actions: commands)
        super.init()
        pin.onChange = { [weak self] pinned in self?.applyPin(pinned) }
        composerMenu.togglePin = { [pin] in pin.toggle() }
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// 热键:开着且在最前 → 收起;否则打开并聚焦输入框。
    func toggle() {
        if let window, window.isVisible, window.isKeyWindow {
            window.close()
        } else {
            show()
        }
    }

    func show() {
        let window = makeWindow()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // 系统可能不批准激活(协作式激活):窗口本身也提到最上层,用户一点就拿到键盘(同设置窗口)
        raise()
        // 透明窗口的阴影按已画出的像素算:等 SwiftUI 画完卡片再重算,否则首开可能是方的或没有
        DispatchQueue.main.async { window.invalidateShadow() }
        input.focusToken += 1
    }

    /// 提到最前(不管激活)。设置窗口开着就跟到同一层级:点一下它就能换到前面,不会被置顶的对话窗口一直压着
    func raise() {
        let window = makeWindow()
        SettingsWindow.follow(window.level)
        window.orderFrontRegardless()
    }

    /// 语音输入识别出的文字:接在草稿末尾,输入框拿回焦点(不自动发送,用户确认后再发)。
    func insertDictation(_ text: String) {
        input.draft = ChatVoiceInput.appending(text, to: input.draft)
        input.focusToken += 1
    }

    /// 建窗并记住(已经建过就返回那一扇)。内部可见是给测试:不调 show() 窗口不上屏,查得到层级与桌面规则。
    func makeWindow() -> NSWindow {
        if let existing = window { return existing }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
            // 不可最小化:最小化后不算「开着」,可能被切回菜单栏应用后找不回
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Vela 对话" // 标题栏隐藏,标题仍供窗口菜单与辅助功能使用
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true // 顶栏下沿没有线也靠它,见 ChatView 的 safeAreaBar
        window.titlebarSeparatorStyle = .none
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true // 关闭按钮由卡片右上角提供
        }
        window.standardWindowButton(.zoomButton)?.isEnabled = false // 隐藏的标题栏区域双击不再铺满屏幕
        // 透明窗口:圆角卡片与底色由 SwiftUI 画,阴影跟着卡片轮廓
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let content = ChatView(feed: feed, input: input, pin: pin, voice: voice, onSend: onSend,
                               onClose: { [weak window] in window?.performClose(nil) }, taskActions: taskActions,
                               permissions: permissions, composerMenu: composerMenu, clocks: clocks)
        window.contentView = NSHostingView(rootView: content)
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        self.window = window
        applyPin(pin.isPinned)
        return window
    }

    /// 置顶时窗口所在的层级:比浮窗级低一级——普通窗口全在它下面,状态浮窗(浮窗级)总在它上面。
    /// 不直接用 .floating:那样两者同级,点一下对话窗口就把它盖到浮窗上头,字幕与放行卡被自己的窗口挡住。
    static let pinnedLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
    /// 置顶时的桌面规则,与状态浮窗同一套:所有桌面都跟着,全屏应用上也盖得住
    static let pinnedBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

    private func applyPin(_ pinned: Bool) {
        guard let window else { return } // 还没建窗:建窗时按当前开关设一次
        let level = pinned ? Self.pinnedLevel : .normal
        // 设置窗口先跟过去、自己后改:后改的在前,刚点了置顶按钮的对话窗口不会被它盖住
        if window.isVisible { SettingsWindow.follow(level) }
        window.level = level
        window.collectionBehavior = pinned ? Self.pinnedBehavior : []
    }

    private static let autosaveName = "VelaChatWindow"

    func windowWillClose(_ notification: Notification) {
        voice.discard() // 录音中关窗 = 作废,别让麦克风在看不见的地方开着
        SettingsWindow.follow(.normal) // 置顶的走了,设置窗口不再浮在别的应用上面
        AppWindows.restoreAccessoryIfNoWindows()
    }
}

/// 对话窗口的置顶开关:卡片右上角的置顶按钮显示并切换它,拥有它的窗口控制器经 `onChange` 改层级。
/// 开关由窗口控制器自己建,一个开关只归一扇窗口;记在 UserDefaults,重开窗口、重启应用都照旧。
@MainActor
final class ChatPinModel: ObservableObject {
    /// 记在 UserDefaults 里的键
    static let key = "vela.chat.pinned"

    @Published private(set) var isPinned: Bool
    /// 开关变了叫一声(新值);窗口还没建时控制器自己会略过,建窗时按当前开关设一次
    var onChange: (@MainActor (Bool) -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isPinned = defaults.bool(forKey: Self.key)
    }

    func toggle() {
        isPinned.toggle()
        defaults.set(isPinned, forKey: Self.key)
        onChange?(isPinned)
    }
}

/// 设置窗口与对话窗口共用的激活策略:有普通窗口开着就保持普通应用,全关了才回菜单栏应用。
@MainActor
enum AppWindows {
    static func restoreAccessoryIfNoWindows() {
        // 关闭回调时窗口可能还算可见:下一轮再看
        DispatchQueue.main.async {
            let open = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
            if !open { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

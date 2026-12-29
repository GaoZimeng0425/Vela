import AppKit
import Combine
import HotkeyCenter
import Session
import SwiftUI

/// 对话窗口(ADR-0021):普通 AppKit 窗口承载 SwiftUI 内容——全局热键在视图层之外触发,要能随时开关。
/// 窗口开着时应用临时切为普通应用(拿得到键盘);所有窗口都关了再切回菜单栏应用(`AppWindows`)。
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    private let feed: ChatFeed
    private let onSend: (String, [InputAttachment], DraftPointingBatch?) -> Void
    private let voice: ChatVoiceInput
    private var window: NSWindow?
    /// 草稿(发送失败时还回输入框)
    let input: ChatInputModel
    /// 收指向的那一路(ADR-0049):草稿批走它开批、装填、订阅落定;nil = 没接(测试、界面预览),按钮只出不下
    private let pointing: PointingController?
    /// 草稿装填期的 Esc:卸下并吞掉;装填期间让出会话期的 Esc(严格配对)
    private let armKeys = ArmEscapeKeys()
    /// 选文件面板开着时让出全局的 Esc(不让的话面板收不到,按下去反而打断了 Agent)
    var yieldEscape: (Bool) -> Void = { $0 ? SessionEscape.beginYield() : SessionEscape.endYield() }
    /// 让用户选文件,回话带选中的几个,nil = 取消。测试一律换掉:NSOpenPanel 一建出来就连系统的面板服务,
    /// 回调撞上测试进程的线程会让整个进程崩掉
    var chooseFiles: @MainActor (NSWindow, @escaping @MainActor ([URL]?) -> Void) -> Void = ChatWindowController.openPanel

    private var isPickingFiles = false
    /// 看大图的入口与缩略图的登记处,一扇窗口一套
    let viewer: ImageViewerCenter
    let gallery: AttachmentGallery
    private var viewerWatches: Set<AnyCancellable> = []

    /// 会话附件目录里一张图的位置(名字、会话编号);气泡的缩略图用
    private let attachmentImage: (String, String) -> URL?
    private let taskActions: ChatTaskActions
    /// 输入框下方的权限档菜单(ADR-0025);nil = 不出
    private let permissions: PermissionOptions?
    /// 置顶开关(ADR-0021 第 7 条):卡片右上角的置顶按钮切换它,层级由这里的回调落到窗口上
    let pin: ChatPinModel
    /// 输入框的「/ 与 $ 命令弹窗」:置顶在这里接,其余命令由组装根经 `commands` 接
    let composerMenu: ComposerMenuModel
    /// 输入卡片底排的模型与思考强度;nil = 不出
    private let modelInfo: ComposerModelInfo?
    /// 各轮计时的共享对象(ADR-0036):窗口与远程适配器读同一份;没接(测试)就自己造一份不看着列表的
    let clocks: TurnClockMonitor

    init(feed: ChatFeed, voice: ChatVoiceInput, clocks: TurnClockMonitor? = nil, permissions: PermissionOptions? = nil,
         taskActions: ChatTaskActions = .inert, pinDefaults: UserDefaults = .standard,
         commands: ComposerCommandActions = .inert, store: AttachmentStore = .standard,
         modelInfo: ComposerModelInfo? = nil,
         attachmentImage: @escaping (String, String) -> URL? = { _, _ in nil },
         pointing: PointingController? = nil, nextOwner: @escaping @MainActor () -> UInt64 = { 0 },
         onSend: @escaping (String, [InputAttachment], DraftPointingBatch?) -> Void) {
        self.attachmentImage = attachmentImage
        self.feed = feed
        self.input = ChatInputModel(store: store)
        self.voice = voice
        self.clocks = clocks ?? TurnClockMonitor()
        self.permissions = permissions
        self.modelInfo = modelInfo
        self.taskActions = taskActions
        self.pointing = pointing
        self.pin = ChatPinModel(defaults: pinDefaults) // 自己造:一个开关只归这一扇窗口
        self.onSend = onSend
        self.composerMenu = ComposerMenuModel(actions: commands)
        let viewer = ImageViewerCenter()
        self.viewer = viewer
        self.gallery = AttachmentGallery(viewer: viewer)
        super.init()
        pin.onChange = { [weak self] pinned in self?.applyPin(pinned) }
        composerMenu.togglePin = { [pin] in pin.toggle() }
        input.notice = { [feed] text in feed.addNotice(text) }
        // 大图开着时草稿看不见:拖放、粘贴都不往里加
        input.canAccept = { [approvals = taskActions.approvals, weak viewer] in
            approvals?.pending.isEmpty != false && viewer?.isPresented != true
        }
        input.pickFiles = { [weak self] in self?.pickAttachments() }
        input.nextPointingOwner = nextOwner // 第一次为草稿装填时领(ADR-0049)
        input.armTool = { [weak self] tool in self?.armDraft(tool) }
        input.unloadTool = { [weak self] in _ = self?.pointing?.unloadIfLoaded() }
        input.handOverBatch = { [weak self] in self?.handOverDraftPointing() }
        // 指向块的 x:控制器同一拍把这一处也撤掉(账、屏上记号、浮条「已选」行),不然成了幽灵项(ADR-0049 真机反馈)
        input.discardPointing = { [weak self] ordinal in self?.discardDraftPointing(ordinal) }
        // 控制器撤了一处(浮条「已选」行的 x,或指向块的 x 撤成):草稿把对应的块去掉
        pointing?.onPointedRemoved = { [weak self] removedOwner, order in
            guard let self, removedOwner == self.input.pointingOwner else { return } // 别的批的不收
            self.input.removePointedByOrdinal(order)
        }
        pointing?.onArmedChanged = { [weak self] owner, tool in self?.armedChanged(owner: owner, tool: tool) }
        wireViewer()
    }

    private func wireViewer() {
        viewer.yieldEscape = { [weak self] in self?.yieldEscape($0) }
        viewer.canOpen = { [approvals = taskActions.approvals] in approvals?.pending.isEmpty != false }
        // 来审批:立刻收起大图让出审批卡
        taskActions.approvals?.$pending
            .filter { !$0.isEmpty }
            .sink { [weak viewer] _ in MainActor.assumeIsolated { viewer?.dismissNow() } }
            .store(in: &viewerWatches)
        // 切换对话、重新开始:原位没了,大图淡出。值在改之前发出来,下一拍再看
        feed.$messages
            .sink { [weak self] _ in Task { @MainActor in self?.closeStaleViewer() } }
            .store(in: &viewerWatches)
    }

    private func closeStaleViewer() {
        guard case let .message(conversation, _, _) = viewer.model?.current.place, conversation != feed.conversationID else { return }
        viewer.close(lands: false) // 这一刻旧缩略图可能还登记着,别飞向旧位置
    }

    private func pickAttachments() {
        guard let window, window.attachedSheet == nil, !isPickingFiles, input.canAccept() else { return }
        isPickingFiles = true
        yieldEscape(true)
        chooseFiles(window) { [weak self] urls in
            self?.endPicking()
            guard let self, let urls else { return }
            input.add(urls.map { .file($0) })
            input.focusToken += 1
        }
    }

    /// 系统的选文件面板,挂成窗口的表单:对话窗口置顶时它也在上面,不会被自己挡住
    private static func openPanel(for window: NSWindow, done: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        panel.beginSheetModal(for: window) { done($0 == .OK ? panel.urls : nil) }
    }

    /// 与 `pickAttachments` 里让出的那一下配对;面板回话与关窗都走这里,只还一次
    private func endPicking() {
        guard isPickingFiles else { return }
        isPickingFiles = false
        yieldEscape(false)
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
        focusInput()
    }

    /// 大图开着时焦点归它,不抢回输入框
    private func focusInput() {
        if !viewer.isPresented { input.focusToken += 1 }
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
        focusInput()
    }

    // MARK: - 指点(ADR-0049)

    /// 选中一件工具:第一次为草稿装填才开批——领号、开批(工具栏浮出、工具键不启用)、订阅落定(只收这一批的号);
    /// 之后装填态已归这一批,直接同步换装,不再 begin(同号重开批账,先前钉住的会被提前退掉)。
    /// 装填态被按住说话那路接走过,再选时 begin 只接手装填态(同号幂等),批里攒的指向不动。
    /// 全程同步(开批的身子没有挂起点,照 cancelNow 的先例抽了 beginNow):begin 完才 arm,
    /// 连点两件工具时后点的必然后到、覆盖先点的。录音中入口照常可用
    private func armDraft(_ tool: PointingTool) {
        guard let pointing else { return }
        input.beginPointingBatchIfNeeded()
        guard let owner = input.pointingOwner else { return }
        reportToolbarLayout() // 工具栏浮在输入卡片旁:位置先报去(挪窗、改尺寸时也报)
        if !pointing.holdsArming(owner) {
            pointing.beginNow(.draft(owner: owner))
            pointing.onPointed = { [weak self] pointedOwner, order, pointedInput in
                guard pointedOwner == owner else { return } // 别的批(按住说话)落定的不收
                self?.input.addPointed(pointedInput, ordinal: order)
            }
        }
        pointing.arm(tool)
    }

    /// 装填态变了:草稿批装填着 → 按钮正选中、对话窗口临时提到覆盖窗之上(覆盖窗是浮窗级减一,
    /// 不提的话装填时鼠标事件被覆盖窗接走、这粒按钮点不到);卸下恢复原层级(置顶的回 pinnedLevel,没置顶的回 .normal)。
    /// 号不是自己的(装填态被按住说话那批接走)、或这一批被收走作废(号已摘)时自己装填着 → 都按「自己被卸下」处理:
    /// 不然对话窗口的 Esc 监视器会去卸按住说话那批的装填。别的批装填、自己本来没装填:不碰对话窗口
    private func armedChanged(owner: UInt64?, tool: PointingTool?) {
        if let owner, owner == input.pointingOwner {
            input.armedTool = tool
        } else if input.armedTool != nil {
            input.armedTool = nil
        } else {
            return
        }
        applyArmingLevel()
        syncArmKeys()
    }

    /// 装填着提到 `.floating`(在覆盖窗之上),卸下走现有的 `applyPin` 恢复
    private func applyArmingLevel() {
        guard let window else { return }
        if input.isPointingArmed {
            window.level = .floating
            pointing?.raiseToolbar() // 提层后再把工具栏置前一次:同一层里后置前者在上面,浮条才点得到
        } else {
            applyPin(pin.isPinned)
        }
    }

    // MARK: 工具栏的位置(ADR-0049 真机反馈)

    /// 工具栏的第二个位置源(组装根接到 `PointingSurface`,锚是对话窗口):
    /// 报输入卡片所在的这扇窗的屏幕矩形与所在屏的可用区域
    var toolbarLayoutReporter: (@MainActor (_ card: NSRect, _ visible: NSRect) -> Void)?

    /// 工具栏浮在输入卡片旁:开批、挪窗、改尺寸时报一次。窗没建、屏定不下来时不报
    private func reportToolbarLayout() {
        guard let window, let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        toolbarLayoutReporter?(window.frame, visible)
    }

    /// 草稿装填期 Esc 的接管与还回:只在「窗口是当前键盘窗口、且装填着」时挂;卸下或失去键盘就还(严格配对、只还一次)
    private func syncArmKeys() {
        if input.isPointingArmed, window?.isKeyWindow == true {
            armKeys.install { [weak self] in _ = self?.pointing?.unloadIfLoaded() }
        } else {
            armKeys.remove()
        }
    }

    /// 发送经这里把草稿批交给控制器收尾(视图在 `clearPointing()` 清号**之前**调,ADR-0049):
    /// 有指向块按「交出」收(`handOverNow`:卸装填、收覆盖窗、清记号、截图槽落定、钉移交);
    /// 只有号没有块按「作废」收(`cancelNow`:批、代号、钉、覆盖窗都不留到重启)。
    /// 两条路都把层级与 Esc 监视器放回没装填的样子——控制器回的 `onArmedChanged` 在号还在时已处理一遍,
    /// 这里兜底的是「有批没装填」的情况(收批不触发装填态上报)
    func handOverDraftPointing() {
        if let owner = input.pointingOwner {
            if input.pointed.isEmpty {
                pointing?.cancelNow(owner: owner)
            } else {
                pointing?.handOverNow(owner: owner)
            }
        }
        applyArmingLevel()
        syncArmKeys()
    }

    /// 指向块的 x(ADR-0049 真机反馈):控制器把这一处撤掉(块已在 `removePointed` 里去掉,
    /// 序号是去块之前取好的);撤成才回 `onPointedRemoved`,那时块已不在,无重复
    private func discardDraftPointing(_ ordinal: Int) {
        guard let pointing, let owner = input.pointingOwner else { return }
        _ = pointing.remove(ordinal, owner: owner)
    }

    /// 作废草稿批(「重新开始对话」的两条路都汇到这里):放钉、清块、号置空。
    /// 关窗不清(草稿本就不存盘,重启自然丢)
    func discardDraftPointing() async {
        guard let owner = input.pointingOwner else { return }
        await pointing?.cancel(owner: owner)
        input.clearPointing()
        applyArmingLevel() // cancel 里装填态已随批收走,层级在这里兜底恢复
        syncArmKeys()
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
        window.titlebarAppearsTransparent = true // 顶栏下沿没有线也靠它(ADR-0027 第 11 节)
        window.titlebarSeparatorStyle = .none
        CardWindowKeys.install(in: window)
        window.standardWindowButton(.zoomButton)?.isEnabled = false // 隐藏的标题栏区域双击不再铺满屏幕
        // 透明窗口:圆角卡片与底色由 SwiftUI 画,阴影跟着卡片轮廓
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        let content = ChatView(feed: feed, input: input, pin: pin, voice: voice, onSend: onSend,
                               taskActions: taskActions, permissions: permissions, composerMenu: composerMenu, modelInfo: modelInfo, clocks: clocks,
                               attachmentImage: attachmentImage, gallery: gallery)
        let host = ChatHostingView(rootView: CardWindowRoot(in: window, minSize: NSSize(width: 360, height: 392)) { content })
        host.drop = AttachmentDrop(input: input)
        window.contentView = host
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        self.window = window
        applyPin(pin.isPinned)
        return window
    }

    /// 置顶时窗口所在的层级:比浮窗级低两级——普通窗口全在它下面,覆盖窗(浮窗级减一)与状态浮窗、
    /// 指点工具栏(浮窗级)总在它上面。不直接用 .floating:那样指点覆盖窗会被自己的对话窗口盖住,
    /// 装填着指下层元素时点不到;状态浮窗与字幕、放行卡也不能被自己的窗口挡住。
    static let pinnedLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 2)
    /// 置顶时的桌面规则,与状态浮窗同一套:所有桌面都跟着,全屏应用上也盖得住
    static let pinnedBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

    private func applyPin(_ pinned: Bool) {
        guard let window else { return } // 还没建窗:建窗时按当前开关设一次
        guard !input.isPointingArmed else { return } // 装填中保持浮窗级(在覆盖窗之上,「指点」按钮点得到);卸下时 applyArmingLevel 再按开关落
        let level = pinned ? Self.pinnedLevel : .normal
        // 设置窗口先跟过去、自己后改:后改的在前,刚点了置顶按钮的对话窗口不会被它盖住
        if window.isVisible { SettingsWindow.follow(level) }
        window.level = level
        window.collectionBehavior = pinned ? Self.pinnedBehavior : []
    }

    private static let autosaveName = "VelaChatWindow"

    /// 切去别的应用或窗口:大图让着的全局 Esc 先还回去,在别处按得动打断;草稿装填期的 Esc 同理还回(装填保持)
    func windowDidResignKey(_ notification: Notification) {
        viewer.releaseEscape()
        armKeys.remove()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        viewer.holdEscape()
        syncArmKeys() // 装填保持着:回来是 key 再接管 Esc
    }

    /// 挪窗、改尺寸:工具栏跟着输入卡片走(ADR-0049 真机反馈)
    func windowDidMove(_ notification: Notification) {
        reportToolbarLayout()
    }

    func windowDidResize(_ notification: Notification) {
        reportToolbarLayout()
    }

    func windowWillClose(_ notification: Notification) {
        input.setDropTargeted(false)
        viewer.dismissNow() // 不走动画;Esc 与能不能拖都还回去
        if let window, let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        endPicking() // 面板没回话也要把 Esc 还回去
        voice.discard() // 录音中关窗 = 作废,别让麦克风在看不见的地方开着
        SettingsWindow.follow(.normal) // 置顶的走了,设置窗口不再浮在别的应用上面
        AppWindows.restoreAccessoryIfNoWindows()
    }
}

/// 草稿装填期的 Esc(ADR-0049,仿 SelectorMenuKeys):本地 .keyDown 监视器,Esc → 卸下并吞掉。
/// 装填期间让出会话期的 Esc——它是全局热键,会先把 Esc 截走,本地监视器收不到;
/// install / remove 严格配对(remove 有监视器才还,只还一次)。装填不去抢别的软件的 Esc
/// (`AgentCommands.claimsEscape` 不动):别的应用是 key 时这里根本没挂
@MainActor
final class ArmEscapeKeys {
    private var monitor: Any?

    func install(_ handle: @escaping @MainActor () -> Void) {
        remove()
        SessionEscape.beginYield()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event } // 53 = Esc
            MainActor.assumeIsolated { handle() }
            return nil // 卸下的那一下不再往下发
        }
    }

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            SessionEscape.endYield()
        }
        monitor = nil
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

/// 玻璃卡窗口(对话窗口、任务面板、任务小窗)左上角的系统关闭键。
/// 系统默认把它摆在离左、上各 9 的地方,贴着卡片的大圆角。挂一条空的工具栏,标题栏就是工具栏窗口那种高的,
/// 键离左、上各 19,与设置窗口同一个位置;由系统自己摆,改大小、换标题都不用管(自己挪的话,一改大小就被系统摆回去)
@MainActor
enum CardWindowKeys {
    /// 标题行的内容从这里往右排:关闭键的右沿(19 + 14)再空 12
    static let contentLeading: CGFloat = 45
    /// 关闭键的竖向中线离窗口顶多远(19 + 14 的一半):对话窗口的顶栏按它对齐
    static let keyCenterY: CGFloat = 26

    static func install(in window: NSWindow) {
        let bar = NSToolbar()
        bar.displayMode = .iconOnly // 默认带文字的样式把标题栏撑得更高,盖住底下的置顶键(macOS 27.3 实测)
        bar.allowsDisplayModeCustomization = false // 也不让右键切回那种样式
        window.toolbar = bar
        window.toolbarStyle = .unified
        // 这几扇都不能最小化(见 makeWindow),铺满屏幕也没有意义:另两个键不出
        for button in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
    }
}

/// 玻璃卡窗口里最外面的一层:内容从左上角摆起,铺满整扇窗;窗口最小能到多大只听 `minSize`(连标题栏的高在内)。
/// 承载视图会照「内容的最小高 + 标题栏的高」去撑窗口。挂上工具栏、标题栏变高之后,步骤少的小窗底下就空一截;
/// 套上这一层,里面的内容撑不动它,这一层自己报的先减掉标题栏的高,加回去正好是 `minSize`。
/// 不要改用 safeAreaRegions = []:在正常运行的应用里,窗口每排一遍版长一截标题栏的高,一直长到满屏,
/// 单元测试照不出来(macOS 27.3 实测)
struct CardWindowRoot<Content: View>: View {
    private let minSize: CGSize
    private let content: Content

    /// 要在 `CardWindowKeys.install` 之后建:那时标题栏才是最后的高
    init(in window: NSWindow, minSize: NSSize, @ViewBuilder content: () -> Content) {
        let bar = window.frame.height - window.contentLayoutRect.height
        self.minSize = CGSize(width: minSize.width, height: minSize.height - bar)
        self.content = content()
    }

    var body: some View {
        GeometryReader { _ in content }.frame(minWidth: minSize.width, minHeight: minSize.height)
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

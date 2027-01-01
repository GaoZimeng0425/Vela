import AppKit
import Combine
import HotkeyCenter
import Session
import SwiftUI

/// 对话窗口(ADR-0021):普通 AppKit 窗口承载 SwiftUI 内容——全局热键在视图层之外触发,要能随时开关。
/// 窗口在最前时应用临时切为普通应用(拿得到键盘、Dock 上有图标);切去别的应用窗口就收起、切回菜单栏应用,
/// 置顶着的留在屏上,只是 Dock 上不再有图标(`AppWindows`)。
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
    /// 消息上复制以外的动作(ADR-0059 第三、四批):填回输入框、再答一遍、在会话记录中查看在这里接,念字与另开一条对话由组装根接进来。
    /// 用到才建:里面要抓自己,初始化完之前抓不了
    private lazy var messageActions = ChatMessageActions(
        // 填回输入框是改草稿、要焦点;再答一遍走发送那条路,与打字发出去的一样(运行中就插队);
        // 在会话记录中查看是这场对话的记录文件
        refill: { [input] text in
            input.draft = input.draft.isEmpty ? text : input.draft + "\n" + text
            input.focusToken += 1
        },
        answerAgain: { [onSend] text in onSend(text, [], nil) },
        speak: speak,
        showRecord: { [weak self] in self?.revealRecord(self?.feed.conversationID) },
        fork: fork)
    /// 念字那一路(组装根接);没接就不出「朗读这条」
    private let speak: (@MainActor (String) -> Void)?
    /// 「从这里另开一条对话」那一路(组装根接,走主 Agent);没接就不出
    private let fork: (@MainActor (Int) -> Void)?
    /// 在访达中显示会话记录的那一步;测试换掉,不真开访达
    var revealRecord: @MainActor (String?) -> Void = ChatWindowController.showRecordInFinder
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
    /// 输入卡片上方的待办胶囊(组装根接线);nil = 不出
    private let todoCapsule: TodoCapsuleOffer?
    private let scheduleCapsule: ScheduleCapsuleOffer?
    private let memoryCapsule: MemoryPanelModel?
    private let usageToday: UsageTodayOffer?
    private let planQuota: PlanQuotaMonitor?

    init(feed: ChatFeed, voice: ChatVoiceInput, clocks: TurnClockMonitor? = nil, permissions: PermissionOptions? = nil,
         taskActions: ChatTaskActions = .inert, pinDefaults: UserDefaults = .standard,
         commands: ComposerCommandActions = .inert, store: AttachmentStore = .standard,
         modelInfo: ComposerModelInfo? = nil,
         attachmentImage: @escaping (String, String) -> URL? = { _, _ in nil },
         pointing: PointingController? = nil, nextOwner: @escaping @MainActor () -> UInt64 = { 0 },
         speak: (@MainActor (String) -> Void)? = nil,
         fork: (@MainActor (Int) -> Void)? = nil,
         todoCapsule: TodoCapsuleOffer? = nil, scheduleCapsule: ScheduleCapsuleOffer? = nil,
         memoryCapsule: MemoryPanelModel? = nil, usageToday: UsageTodayOffer? = nil,
         planQuota: PlanQuotaMonitor? = nil,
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
        self.speak = speak
        self.fork = fork
        self.todoCapsule = todoCapsule
        self.scheduleCapsule = scheduleCapsule
        self.memoryCapsule = memoryCapsule
        self.usageToday = usageToday
        self.planQuota = planQuota
        self.composerMenu = ComposerMenuModel(actions: commands)
        let viewer = ImageViewerCenter()
        self.viewer = viewer
        self.gallery = AttachmentGallery(viewer: viewer)
        super.init()
        pin.onChange = { [weak self] pinned in self?.applyPin(pinned) }
        composerMenu.togglePin = { [pin] in pin.toggle() }
        input.notice = { [feed] text in feed.addNotice(text) }
        // 大图开着时草稿看不见:拖放、粘贴都不往里加
        input.canAccept = { [actions = taskActions, weak viewer] in
            !actions.covered && viewer?.isPresented != true
        }
        input.pickFiles = { [weak self] in self?.pickAttachments() }
        input.nextPointingOwner = nextOwner // 第一次为草稿装填时领(ADR-0049)
        input.startPointing = { [weak self] in self?.enterPointing() }
        input.handOverBatch = { [weak self] in self?.handOverDraftPointing() }
        // 指向块的 x:控制器同一拍把这一处也撤掉(账、屏上记号),不然成了幽灵项(ADR-0049)
        input.discardPointing = { [weak self] ordinal in self?.discardDraftPointing(ordinal) }
        // 屏上记号的 x:控制器撤成后把对应的指向块从草稿里去掉(两路都有;只认草稿批的号,ADR-0049 第三轮真机反馈)
        pointing?.onPointedRemoved = { [weak self] owner, ordinal in
            guard let self, owner == self.input.pointingOwner else { return }
            self.input.removePointedByOrdinal(ordinal)
        }
        // 胶囊的关闭钮:结束这次指点,回到对话窗口(ADR-0049 第二轮真机反馈)
        pointing?.onCapsuleClose = { [weak self] in self?.closePointingCapsule() }
        pointing?.onArmedChanged = { [weak self] owner, tool in self?.armedChanged(owner: owner, tool: tool) }
        wireViewer()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appResignedActive), name: NSApplication.didResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func wireViewer() {
        viewer.yieldEscape = { [weak self] in self?.yieldEscape($0) }
        viewer.canOpen = { [actions = taskActions] in !actions.covered }
        // 席位上来了卡(审批卡或问卡):立刻收起大图让出位置
        let coverings: [AnyPublisher<Bool, Never>] = [
            taskActions.approvals?.$pending.map { !$0.isEmpty }.eraseToAnyPublisher(),
            taskActions.questions?.$pending.map { $0 != nil }.eraseToAnyPublisher(),
        ].compactMap { $0 }
        for covering in coverings {
            covering
                .filter { $0 }
                .sink { [weak viewer] _ in MainActor.assumeIsolated { viewer?.dismissNow() } }
                .store(in: &viewerWatches)
        }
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
    /// 用户开着对话窗口:为指点收起的那一会儿也算开着(关了胶囊它就回来)。主 Agent 的状态上不上浮窗、收尾弹不弹通知看它
    private(set) var isOpen = false { didSet { if isOpen != oldValue { onOpenChanged?() } } }
    var onOpenChanged: (@MainActor () -> Void)?
    /// 用户正看着它:窗口开着,Vela 也在最前。被别的应用盖住、置顶着但人在别的应用里,都不算
    var isInFront: Bool { isVisible && NSApp.isActive }
    /// Vela 到了最前,或离开了最前
    var onFrontChanged: (@MainActor () -> Void)?

    /// 对话窗口的指点胶囊开着(窗口为此收起;ADR-0049 第二轮真机反馈):
    /// Esc 的占用跟着它走(开着就占,关了就放),组装根经 `AgentCommands.extraEscClaim` 读它
    private(set) var isPointingCapsuleOpen = false
    /// 胶囊开与关各叫一声(组装根接 `AgentCommands.refreshEscape`,重算 Esc 占不占)
    var onCapsuleChanged: (@MainActor () -> Void)?
    /// 胶囊的摆法(组装根接到 `PointingSurface.layoutCapsule`):窗口收起前所在屏的可用区域
    var capsulePlacer: (@MainActor (_ visible: NSRect) -> Void)?
    /// 胶囊离屏底的距离:与状态浮窗同一个档(`PanelKit` 的 bottomMargin 默认值)
    static let capsuleBottomMargin: CGFloat = 48

    /// 热键:开着且在最前 → 收起;否则打开并聚焦输入框。胶囊开着(窗口为它收着)→ 先结束这次指点,窗口照常出现
    func toggle() {
        if let window, window.isVisible, window.isKeyWindow {
            window.close()
        } else {
            show()
        }
    }

    func show() {
        if isPointingCapsuleOpen { closeCapsuleOnly() } // 被别的方式叫回来:胶囊收、装填卸,窗口照常出现
        let window = makeWindow()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        isOpen = true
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

    @objc private func appBecameActive() {
        if isVisible { NSApp.setActivationPolicy(.regular) }
        onFrontChanged?()
    }

    @objc private func appResignedActive() {
        onFrontChanged?()
        // 切换激活策略、点通知时会闪断一下:稍等再看,真离开了才收
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !NSApp.isActive else { return }
            self?.leaveFront()
        }
    }

    /// 人去了别的应用:窗口收起,草稿留着。置顶的、正开着选文件面板的、正在录音的不收
    func leaveFront() {
        if let window, window.isVisible, !pin.isPinned, window.attachedSheet == nil, voice.phase == .idle { window.close() }
        AppWindows.restoreAccessoryIfNoWindows()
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

    /// 别处要把一句话交到这里来填(待办面板的「添加一列…」「改名…」,ADR-0065):打开窗口,引子接在草稿末尾,
    /// 光标落到输入框;不自动发送,用户补完再说
    func prefill(_ text: String) {
        show()
        input.draft = input.draft.isEmpty ? text : input.draft + "\n" + text
        focusInput()
    }

    // MARK: - 指点(ADR-0049)

    /// 底排「指点」一键进入(ADR-0049 第二轮真机反馈):窗口收起(对象不销毁,草稿与录音都留着),
    /// 桌面浮出工具胶囊(窗口收起前所在屏的底部中央),用户在胶囊上挑工具。
    /// 第一次为草稿装填才开批(领号、开批不带工具键、订阅落定只收这一批的号);
    /// 批已开的(关过胶囊再进)begin 同号幂等,批账与指向块不动。全程同步。录音中入口照常可用
    func enterPointing() {
        guard let pointing else { return }
        input.beginPointingBatchIfNeeded()
        guard let owner = input.pointingOwner else { return }
        reportCapsuleLayout() // 窗口还在屏上,屏取得准;先报摆法再收窗
        isPointingCapsuleOpen = true
        window?.orderOut(nil)
        if !pointing.holdsArming(owner) {
            pointing.beginNow(.draft(owner: owner))
            pointing.onPointed = { [weak self] pointedOwner, order, pointedInput in
                guard pointedOwner == owner else { return } // 别的批(按住说话)落定的不收
                self?.input.addPointed(pointedInput, ordinal: order)
            }
        }
        onCapsuleChanged?() // Esc 的占用跟着变
    }

    /// 关胶囊(胶囊的关闭钮、Esc、或窗口被别的方式叫回来):卸装填、胶囊收起、窗口原位原样回来;
    /// 批与指向块留着(已指的排在输入框上方),再点「指点」进到同一批
    func closePointingCapsule() {
        guard isPointingCapsuleOpen else { return }
        closeCapsuleOnly()
        show()
    }

    /// 全局 Esc 问进来的一下(组装根经 `AgentCommands.escapeIntercept` 接;带副作用,别处别调):
    /// 胶囊开着 → 关胶囊回到对话窗口,返回 true(这一按已被接管,不再打断);没开 → 返回 false,什么都不动
    func escapePressed() -> Bool {
        guard isPointingCapsuleOpen else { return false }
        closePointingCapsule()
        return true
    }

    /// 只收胶囊与装填,不动窗口(show / closePointingCapsule 各自接窗口那半)
    private func closeCapsuleOnly() {
        isPointingCapsuleOpen = false
        pointing?.endArming()
        onCapsuleChanged?()
    }

    /// 装填态变了:草稿批装填着什么工具,记在草稿上(窗口藏在胶囊后面,界面上没有要跟着变的)。
    /// 按住说话那路开批(beginNow 开头必报 `(owner, nil)`,没装填工具也报)且胶囊开着 → 胶囊结束:
    /// 只清标志、叫一声 Esc 重算——不卸它刚接手的装填、不收它的小条,也不把窗口弹回前台
    /// (录音里不抢用户正指的东西);窗口保持收起,用对话窗口热键或菜单栏叫回
    private func armedChanged(owner: UInt64?, tool: PointingTool?) {
        if let owner, owner == input.pointingOwner {
            input.armedTool = tool
        } else if input.armedTool != nil {
            input.armedTool = nil
        }
        if let owner, owner != input.pointingOwner, isPointingCapsuleOpen {
            isPointingCapsuleOpen = false
            isOpen = false // 窗口不跟着回来了
            onCapsuleChanged?()
        }
    }

    /// 胶囊的摆法:窗口收起前所在屏的底部中央,离屏底与状态浮窗同距。窗口没建、屏定不下来时不报
    private func reportCapsuleLayout() {
        guard let window, let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        capsulePlacer?(visible)
    }

    /// 发送经这里把草稿批交给控制器收尾(视图在 `clearPointing()` 清号**之前**调,ADR-0049):
    /// 有指向块按「交出」收(`handOverNow`:卸装填、收胶囊与覆盖窗、清记号、截图槽落定、钉移交);
    /// 只有号没有块按「作废」收(`cancelNow`:批、代号、钉、覆盖窗都不留到重启)
    func handOverDraftPointing() {
        if let owner = input.pointingOwner {
            if input.pointed.isEmpty {
                pointing?.cancelNow(owner: owner)
            } else {
                pointing?.handOverNow(owner: owner)
            }
        }
    }

    /// 指向块的 x(ADR-0049):控制器把这一处撤掉(块已在 `removePointed` 里去掉,
    /// 序号是去块之前取好的),屏上的记号与笔迹跟着清
    private func discardDraftPointing(_ ordinal: Int) {
        guard let pointing, let owner = input.pointingOwner else { return }
        _ = pointing.remove(ordinal, owner: owner)
    }

    /// 作废草稿批(「重新开始对话」的两条路都汇到这里):放钉、清块、号置空。
    /// 胶囊开着先关掉(批都没了,「为胶囊收窗」一起结束,窗口跟着回来)。
    /// 关窗不清(草稿本就不存盘,重启自然丢)
    func discardDraftPointing() async {
        if isPointingCapsuleOpen { closePointingCapsule() }
        guard let owner = input.pointingOwner else { return }
        await pointing?.cancel(owner: owner)
        input.clearPointing()
    }

    /// 在访达中显示这场对话的会话记录(数据目录下 `sessions/<编号>.jsonl`);没接上对话就什么都不做
    static func showRecordInFinder(_ conversationID: String?) {
        guard let conversationID, !conversationID.isEmpty else { return }
        let file = VelaHome.url("sessions").appendingPathComponent("\(conversationID).jsonl")
        NSWorkspace.shared.activateFileViewerSelecting([file])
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
                               taskActions: taskActions, messageActions: messageActions, permissions: permissions,
                               composerMenu: composerMenu, modelInfo: modelInfo, clocks: clocks,
                               attachmentImage: attachmentImage, gallery: gallery, todoCapsule: todoCapsule,
                               scheduleCapsule: scheduleCapsule, memoryCapsule: memoryCapsule, usageToday: usageToday, planQuota: planQuota)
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
        let level = pinned ? Self.pinnedLevel : .normal
        // 设置窗口先跟过去、自己后改:后改的在前,刚点了置顶按钮的对话窗口不会被它盖住
        if window.isVisible { SettingsWindow.follow(level) }
        window.level = level
        window.collectionBehavior = pinned ? Self.pinnedBehavior : []
    }

    private static let autosaveName = "VelaChatWindow"

    /// 切去别的应用或窗口:大图让着的全局 Esc 先还回去,在别处按得动打断
    func windowDidResignKey(_ notification: Notification) {
        viewer.releaseEscape()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        viewer.holdEscape()
    }

    func windowWillClose(_ notification: Notification) {
        input.setDropTargeted(false)
        viewer.dismissNow() // 不走动画;Esc 与能不能拖都还回去
        if let window, let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        endPicking() // 面板没回话也要把 Esc 还回去
        voice.discard() // 录音中关窗 = 作废,别让麦克风在看不见的地方开着
        SettingsWindow.follow(.normal) // 置顶的走了,设置窗口不再浮在别的应用上面
        AppWindows.restoreAccessoryIfNoWindows()
        isOpen = false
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
/// Vela 不在最前时,留在屏上的对话窗口(置顶着)不算:Dock 上不该有它
@MainActor
enum AppWindows {
    static func restoreAccessoryIfNoWindows() {
        // 关闭回调时窗口可能还算可见:下一轮再看
        DispatchQueue.main.async {
            let open = NSApp.windows.contains { window in
                window.isVisible && window.canBecomeMain && !(window is NSPanel)
                    && (NSApp.isActive || !(window.delegate is ChatWindowController))
            }
            if !open { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

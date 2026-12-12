import SwiftUI
import HotkeyCenter
import AudioIn
import Transcriber
import ComputerUse
import StatusSurface
import Permissions
import Session
import Speaker
import UsageStats
import ShortcutsBridge
import Provider
import CommonTools
import ScreenContext
import AgentCore
import EventCore
import TaskBoard
import ComputerUse

/// 依赖容器:全仓唯一允许引用具体实现做组装的地方(ADR-0001)。
@MainActor
final class AppEnvironment: ObservableObject {
    /// 数据根目录与旧数据搬迁在 `VelaApp.init` 里先做(用量统计等默认参数在 init 之前就会读盘;ADR-0020)
    static let shared = AppEnvironment()

    /// 状态浮窗经 menuUpdate 闭包回写的菜单栏状态(标题文案 + 随状态切换的 SF Symbol)
    @Published var menuTitle: String = "Vela 就绪"
    @Published var menuIcon: String = "waveform.circle"
    /// 最新权限快照(巡检 + 授权后广播;菜单逐项渲染)
    @Published var permissionReports: [PermissionReport] = []
    /// 快捷指令桥(菜单触发;M2 后同时作为 run_shortcut 工具底座)
    @Published var shortcutNames: [String] = []
    @Published var shortcutResult: String?
    /// 三个热键当前录制的组合(没设 = 不在字典里);设置里改完刷新,菜单展示
    @Published private(set) var hotkeyLabels: [HotkeyAction: String] = [:]
    /// 确认式按下阈值(毫秒;设置里调,即时生效)
    @Published private(set) var holdThresholdMs: Int
    private let hotkeyPrefs: HotkeyPreferences

    let hotkeys: any HotkeySourcing
    let audio: any AudioSourcing
    let transcriber: any Transcribing
    let injector: any TextInjecting
    let status: any StatusPresenting
    let permissions: PermissionCenter
    /// 会话协调器:热键 → 会话(同一时刻只有一个;新按下 = 打断旧的)
    let coordinator: SessionCoordinator
    /// 事件总线(ADR-0015 / ADR-0023):入向事实 → 去重 → 日志库(events.sqlite)→ 按路由表投给节点;无人接只记录
    let eventHub: EventHub
    /// 路由表加载器:内建默认表 + ~/.vela/routes.json(存在就整份替换),监视热重载
    let routeLoader: RouteTableLoader
    /// 任务看板(ADR-0024 4.6):路由表上的 board 节点,状态由事件日志重放算出
    let taskBoard: TaskLedger
    /// 看板的启动流程(补发失败事件 → 从头重放 → 等重放完成)。第 6 步两类 agent 的适配器要 await 它的 value 之后再接上
    let taskBoardStartup: Task<TaskBoardStartup.Outcome, Never>
    /// 上次启动已提示过的「看板跳过的事件」序号(UserDefaults 键):历史坏事件不每次启动都弹
    nonisolated private static let notifiedRejectionKey = "taskBoard.notifiedRejectionSeq"
    /// 有效前台应用观察者(持有它才持续更新,闭包只强引用其内部 store)
    let frontmostTracker: FrontmostTracker
    /// AX 快照器(观察 / 工具 / 指点共用一张 ref 表;指点入口按屏幕点查元素用)
    let snapshotter: AXSnapshotter
    /// 主 Agent(ADR-0024 4.3):全机一份长期会话,只派活、转述
    let main: MainAgentRunner
    /// 两类 Agent 的组装:干活 Agent 池、放行中心、入口、看板到消息列表的转交
    let agents: AgentAssembly
    /// 按住 Agent 热键:只管收音识别,说出的话作为事件进主 Agent
    let capture: UtteranceCapture
    /// 对话窗口的消息列表(语音与文字同一条对话,ADR-0021)
    let chatFeed: ChatFeed
    /// 对话窗口(菜单栏项与全局热键开关)
    lazy var chatWindow: ChatWindowController = ChatWindowController(
        feed: chatFeed, voice: chatVoice, taskActions: agents.taskActions) { [weak self] text in self?.sendTyped(text) }
    /// 对话窗口的语音输入按钮:收音走会话协调器,识别结果放进输入框
    lazy var chatVoice: ChatVoiceInput = ChatVoiceInput(
        transcriber: transcriber, coordinator: coordinator,
        onText: { [weak self] text in self?.chatWindow.insertDictation(text) },
        onError: { [weak self] message in self?.chatFeed.addNotice(message) })
    let sound: any FeedbackSounding
    let stats: any UsageStatsRecording
    let shortcuts: any ShortcutsRunning

    init(
        hotkeys: (any HotkeySourcing)? = nil,
        audio: any AudioSourcing = AudioEngineSource(),
        transcriber: any Transcribing = HybridTranscriber(
            engine: SpeechAnalyzerEngine(
                input: .microphone,
                locale: Locale(identifier: "zh-CN"),
                // 工单 23:VELA_TRANSCRIBER_MODULE=dictation 实机试听写专用模块(默认通用,不改代码可切)
                module: TranscriberModuleKind(
                    rawValue: ProcessInfo.processInfo.environment["VELA_TRANSCRIBER_MODULE"] ?? "") ?? .generic,
                levelMeter: .microphone  // 对话窗口语音按钮的波形读这里
            ),
            finalizer: SystemFinalDraft()   // 工单 03:终稿=系统定稿直通;重解码后端(whisper/NemoNoise/云端)按票换入
        ),
        injector: any TextInjecting = TextInjector(),
        status: (any StatusPresenting)? = nil,
        permissions: PermissionCenter = PermissionCenter(),
        dictation: (any SessionMode)? = nil,
        sound: any FeedbackSounding = NSSoundFeedback(),
        stats: any UsageStatsRecording = JSONUsageStatsStore(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner()
    ) {
        // 全局热键:KeyboardShortcuts 注册用户在设置里录的组合(无需权限,ADR-0012)
        let hotkeyPrefs = HotkeyPreferences()
        self.hotkeyPrefs = hotkeyPrefs
        holdThresholdMs = hotkeyPrefs.holdThresholdMs
        self.hotkeys = hotkeys ?? GlobalHotkeySource(config: hotkeyPrefs.engineConfig())

        self.audio = audio
        self.transcriber = transcriber
        self.injector = injector

        let presenter: any StatusPresenting
        if let status {
            presenter = status
        } else {
            // 闭包体内取 shared(调用期求值,init 已完成;不得在捕获列表里求值,会递归)
            presenter = StatusPanelController(menuUpdate: { update in
                AppEnvironment.shared.menuTitle = update.title
                AppEnvironment.shared.menuIcon = update.icon
            })
        }
        self.status = presenter
        self.permissions = permissions
        // 屏幕上下文:AX 快照器由传感器(采快照、刷新 ref 表)与工具(按 ref 操作)共享同一实例
        // 有效前台应用(工单 22):前台是 Vela 自己(如设置窗口)时,观察 / 门控 / 截图
        // 都回退到最近激活的他应用,且永不向自身进程发 AX 读——曾把 SwiftUI 拖下主线程崩溃
        let frontmostTracker = FrontmostTracker()
        self.frontmostTracker = frontmostTracker
        let screenCapturer = ScreenCaptureKitCapturer(frontmost: frontmostTracker.effectiveFrontmost)
        let snapshotter = AXSnapshotter(frontmost: frontmostTracker.effectiveFrontmost)
        self.snapshotter = snapshotter
        // 模型(ADR-0011 方案 B):决策 = 文本模型看 AX 观察;视觉 = look 工具按需看截图。
        // 名称/强度/多模态开关来自设置(工单 10,ModelPreferences);无 key 装「一用就报错」占位;
        // 多模态关 → vision 传 nil,look 从工具目录摘除(纯文本决策)。
        let brainModel: any LanguageModel
        let visionModel: (any LanguageModel)?
        if let key = APIKeys.resolveZAI() {
            var brainConfig = OpenAICompatibleClient.Config(apiKey: key)
            brainConfig.model = ModelPreferences.brainModel
            brainConfig.reasoningEffort = ModelPreferences.reasoningEffort
            brainModel = OpenAICompatibleClient(config: brainConfig)
            if ModelPreferences.multimodal {
                var visionConfig = OpenAICompatibleClient.Config(apiKey: key)
                visionConfig.model = ModelPreferences.visionModel
                visionConfig.visionModel = nil
                visionModel = OpenAICompatibleClient(config: visionConfig)
            } else {
                visionModel = nil
            }
        } else {
            brainModel = UnconfiguredModel()
            visionModel = nil
        }
        // 状态块(2026-11-10):会话级已知事实(已知应用/前台轨迹/已发现元素),
        // 工具回执写入、每轮现画 <vela:ctx> 经 runtimeContext 沉到请求尾部——电脑操作的干活 Agent 与工具注册表共用同一份
        let contextState = ContextState()
        // 工具注册表(九个动作工具 + look);打字走 TextInjector 三级回落
        let toolRegistry = ToolRegistry(
            typing: TextInjectorTyping(injector: injector),
            poster: EscapeYieldingPoster { body in await SessionEscape.yieldDuring(body) },  // Agent 按 Esc 时让出打断键
            elements: snapshotter, shortcuts: shortcuts,
            vision: visionModel, screenshot: { await screenCapturer.screenshot() },
            finder: { await snapshotter.findControls(matching: $0) },  // 票 D1:定向查询
            context: contextState)
        // 会话记录(ADR-0020):听写一场一个 JSONL;主 Agent 那一本长期会话分段记(ADR-0024 4.8 第 8 条)。
        // 保留 30 天(主链上仍要用的段留得更久)、原始录音只留 7 天
        let journal = SessionJournal(directory: VelaHome.url("sessions"))
        // 启动时在后台读一遍主 Agent 的链:拼账交给主 Agent(不占主线程,装好即回填窗口),同一份解析接着做启动清理;
        // 之后每天清一次(菜单栏应用常驻不重启,只在启动时清录音会远超 7 天);目录不进 Time Machine
        let restoring = Task.detached { () -> RestoredLedger? in
            journal.excludeFromBackup()
            let load = journal.loadMainLedger()
            let restored = load.map { journal.restoreLedger(from: $0) }
            // 启动清理用这份解析,做完就放掉(单独一个任务,别让每日循环一直攥着它)
            Task.detached { journal.prune(keepingDays: 30, audioKeepingDays: 7, mainLedger: load) }
            return restored
        }
        Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86_400))
                journal.prune(keepingDays: 30, audioKeepingDays: 7)
            }
        }
        let dictationMode = dictation ?? DictationFlow(
            transcriber: transcriber, injector: injector, status: presenter,
            sound: sound, stats: stats, journal: journal
        )
        // 事件地基(ADR-0023):日志库 + 路由表 + EventHub。内建默认表见 BuiltinRoutes;加载时按任务协议的规则校验(TaskRouteRules)。
        // VELA_EVENT_DEMO=1 时启动数秒后注入一个 demo tick(无人接 → 只记录不唤醒),验证日志库管道。
        // 闭包体内取 shared(调用期求值;init 里报的问题等 init 完成后才在主线程上显示)
        let notice = EventProblemNotice { text in
            Task { @MainActor in AppEnvironment.shared.status.show(.error(text)) }
        }
        let reportEventProblem: @Sendable (EventCoreProblem) -> Void = { notice.report($0) }
        let routeLoader = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: VelaHome.url("routes.json"),
                                           rules: BuiltinRoutes.taskRules.all)
        self.routeLoader = routeLoader
        let initialRoutes = routeLoader.reload()
        notice.reportLoad(initialRoutes.problems)
        do {
            let eventStore = try EventStore(url: VelaHome.url("events.sqlite"))
            self.eventHub = EventHub(store: eventStore, routes: initialRoutes.table, onProblem: reportEventProblem)
        } catch {
            // 不拿内存库兜底:没落盘就不投递。hub 照常构造,但所有事件拒收并报错
            reportEventProblem(.error("事件日志打不开,事件不会被处理:\(error)", area: .storage))
            self.eventHub = EventHub(unavailable: "\(error)", routes: initialRoutes.table, onProblem: reportEventProblem)
        }
        let hubForRoutes = eventHub
        // 任务看板:补发上次没跑完的任务的失败事件 → 看板从头重放(ADR-0024 4.6 第 6 条)
        let taskBoard = TaskLedger(appSource: BuiltinRoutes.appSource)
        self.taskBoard = taskBoard
        self.taskBoardStartup = Task.detached { [eventHub] in
            let outcome = await TaskBoardStartup.run(hub: eventHub, board: taskBoard, onProblem: reportEventProblem)
            // 重放没走完:跳过的事件不全,不汇总也不记「已提示到」,下次启动重放完再算(没走完本身已报错)
            guard outcome.replayCompleted else { return outcome }
            let defaults = UserDefaults.standard
            let summary = TaskBoardStartup.rejectionSummary(
                outcome.rejections, notifiedThrough: defaults.integer(forKey: AppEnvironment.notifiedRejectionKey),
                logBoundary: outcome.logBoundary)
            if let problem = summary.problem { notice.announce(problem) }
            defaults.set(summary.notifiedThrough, forKey: AppEnvironment.notifiedRejectionKey)
            return outcome
        }
        // 两类 Agent(ADR-0024 第 6 节第 6 步):主 Agent 只派活、转述;干活 Agent 一次性、执行类工具只在它们手里。
        // 启动顺序(4.6 第 6 条):看板重放完 → 干活 Agent 的适配器 → 主 Agent 的适配器 → 入口收新事件(AgentAssembly.start)
        let chatFeed = ChatFeed()
        self.chatFeed = chatFeed
        let approvals = TaskCardApprover(status: presenter)  // 放行挂任务卡;恰好一件在等时浮窗也出按钮
        let workerSensors = ScreenSensor(snapshot: { await snapshotter.capture() })  // 文本优先:观察不带图
        let workers = AgentProfile.builtinWorkers.map { profile in
            WorkerAgentRunner(
                profile: profile, model: brainModel, tools: toolRegistry, sensors: workerSensors, approvals: approvals,
                frontmostBundleID: { frontmostTracker.effectiveFrontmost()?.bundleID ?? "" },
                gate: RuleTableGateKeeper(), journal: journal, modelName: ModelPreferences.brainModel,
                frontmostName: { frontmostTracker.effectiveFrontmost()?.localizedName },
                context: contextState,
                // 一次性的运行通常到不了摘要,只做工具结果瘦身(4.8 第 11 条)
                compactor: ToolResultSlimming(budget: ContextBudget(windowTokens: ModelPreferences.contextWindow)))
        }
        let mainTools = AgentAssembly.mainTools(routes: initialRoutes.table, board: taskBoard)
        let main = MainAgentRunner(
            model: brainModel, tools: mainTools, status: presenter, sound: sound, tts: AVSpeechSynthesizerAdapter(),
            journal: journal,  // 会话记录;重启后从这里拼回长期会话的账(ADR-0024 4.8)
            modelName: ModelPreferences.brainModel, feed: chatFeed,
            context: InFlightTasksContext(board: taskBoard),  // 请求尾部现画在途任务(4.3 第 6 条)
            // 步边界记账 + 压缩(ADR-0024 4.8):估算达到窗口 80% 时先把超长工具结果换成短版,仍超就调模型做摘要
            compactor: SummaryCompaction(
                slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: ModelPreferences.contextWindow)),
                model: brainModel, modelName: ModelPreferences.brainModel),
            restoring: restoring)
        self.main = main
        let agents = AgentAssembly(.init(
            hub: eventHub, board: taskBoard, feed: chatFeed, main: main, tools: mainTools, workers: workers,
            approvals: approvals, journal: journal, releasePointing: { snapshotter.releasePointing() }))
        self.agents = agents
        let capture = UtteranceCapture(
            transcriber: transcriber, status: presenter, sound: sound, journal: journal,
            selectedText: { snapshotter.focusedSelectedText() },  // 选区随这句话带走,改写类的活要用
            onUtterance: { [agents] captured in agents.utterance(captured) })
        self.capture = capture
        let coordinator = SessionCoordinator(dictation: dictationMode, agent: capture)
        self.coordinator = coordinator
        Task { @MainActor [agents, taskBoardStartup] in await agents.start(after: taskBoardStartup) }
        // Esc / 点按热键 = 停:收音中的会话关麦作废,主 Agent 停当前这一轮、清空两格;在跑的任务不受影响(4.4 第 7 条)
        SessionEscape.install { [weak coordinator, weak main] in
            guard let coordinator, let main else { return }
            Self.interrupt(coordinator: coordinator, main: main)
        }
        // 只在「空闲 → 忙」时占用 Esc:会话协调器或主 Agent 有一个在忙就占着
        coordinator.onActivityChanged = { [weak main] busy in SessionEscape.setActive(busy || main?.isRunning == true) }
        main.onRunningChanged = { [weak coordinator, weak agents] running in
            SessionEscape.setActive(running || coordinator?.isActive == true)
            if !running { agents?.settlePointing() }
        }
        routeLoader.startWatching { [weak routeLoader] load in
            notice.reportLoad(load.problems)
            DebugLog.write("路由表已重新加载(\(load.origin)):\(load.table.nodes.count) 个节点,\(load.table.routes.count) 条路由")
            // 装的是加载器此刻的当前表,不是这次回调带来的那份:几次重载的 Task 乱序执行时,旧表也不会后装覆盖新表
            guard let routeLoader else { return }
            Task { await hubForRoutes.install(routeLoader.current) }
        }
        if ProcessInfo.processInfo.environment["VELA_EVENT_DEMO"] == "1" {
            let hub = eventHub
            Task.detached {
                try? await Task.sleep(for: .seconds(3))
                let event = SourceEvent(
                    id: "demo@\(Date().timeIntervalSince1970)", type: "demo.tick",
                    summary: "事件管道演示", body: .object(["hello": .string("event-foundation")])
                )
                await hub.receive(event, from: "demo")
                DebugLog.write("VELA_EVENT_DEMO tick 已投递(无人接,仅记录):\(event.id)")
            }
        }
        coordinator.onMissedUtterance = { [presenter, sound] in
            presenter.show(.error("上一个任务刚在收尾,这句没录到,请再说一次"))
            sound.playError()
        }
        self.sound = sound
        self.stats = stats
        self.shortcuts = shortcuts

        // 麦克风授权预请求:启动即弹 TCC 询问,别等到第一次按住热键才发现没权限
        Task { _ = await SpeechAnalyzerEngine.ensureMicPermission() }
        // 语音引擎预热(工单 19):模型常驻后台就绪,首个会话按下即开麦
        if let hybrid = transcriber as? HybridTranscriber {
            Task { await hybrid.prewarm() }
        }

        // 权限:订阅状态流 + 5s 巡检——用户在系统设置里开启后,菜单无需重启自动变绿
        Task { [weak self, permissions] in
            for await reports in permissions.updates() {
                self?.permissionReports = reports
            }
        }
        permissions.startPatrol(every: .seconds(5))
        Task { [permissions] in await permissions.refresh() }
        refreshHotkeyLabels()
        // 对话窗口热键:按下即开 / 关(不走按住判定;ADR-0021)
        ChatWindowHotkey.onToggle { [weak self] in self?.chatWindow.toggle() }
    }

    // MARK: - 对话窗口

    /// 对话窗口发来的文字(ADR-0024 4.4 / 4.10 第 2 条):先把焦点还给原来在用的应用(Agent 的点击 / 按键发往前台,
    /// 窗口占着前台会落进窗口自己;上限 500ms),再交给会话协调器——Agent 在跑就插队,否则开一轮;都不打断进行中的会话。
    /// 切不回去(原应用已退、系统不批准)不再作废这句话:照发,只提示。
    /// 排队等开始期间被打断或被新会话抢先,才算没发出去,文字还回输入框。
    func sendTyped(_ text: String) {
        let shown = text.count > 20 ? String(text.prefix(20)) + "…" : text  // 提示里只引开头
        Task { @MainActor in
            if !(await returnFocusToForeignApp()) {
                chatFeed.addNotice("没能切回原来的应用:「\(shown)」照常发出,前台仍是对话窗口")
            }
            agents.entries.typed(text)  // 打字入口:一条 input.typed 事件,主 Agent 在跑就插队,否则开一轮
        }
    }

    /// Esc / 点按热键(ADR-0024 4.4 第 6、7 条):收音中的会话作废,主 Agent 停当前这一轮;不碰任务
    func interruptAll() {
        Self.interrupt(coordinator: coordinator, main: main)
    }

    private static func interrupt(coordinator: SessionCoordinator, main: MainAgentRunner) {
        let countAtInterrupt = coordinator.sessionCount
        coordinator.interrupt()
        main.stop()
        // 兜底:2s 内同一场还没收尾(某步不响应取消)就先释放 Esc,不让它在全系统失灵
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if coordinator.isStuck(since: countAtInterrupt) { SessionEscape.setActive(false) }
        }
    }

    /// 菜单「重新开始对话」(ADR-0024 4.3 第 7 条):主 Agent 的账归档、另起一本。主 Agent 在跑时不做,提示先停止。
    func startOverAgent() {
        Task { @MainActor [main, status] in
            switch await main.startOver() {
            case .done:
                break  // 消息列表里已有「已重新开始」的提示,浮窗不再闪一下
            case .busy:
                status.show(.error("正在进行中:先按 Esc 停下来,再重新开始"))
            case .notSaved:
                status.show(.error("没能写入会话记录,没有重新开始"))
            }
        }
    }

    /// 让 Vela 离开前台、把前台交还最近一个非 Vela 应用;返回前台是否已不是 Vela(上限 500ms)。
    private func returnFocusToForeignApp() async -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID { return true }
        if let target = frontmostTracker.effectiveFrontmost(), target.pid != ownPID,
           let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated {
            NSApp.yieldActivation(to: app)
            app.activate()
        } else {
            NSApp.deactivate()  // 不知道交给谁:让系统决定下一个前台
        }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID
    }

    // MARK: - 热键

    /// 刷新菜单里展示的组合。
    func refreshHotkeyLabels() {
        hotkeyLabels = Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.compactMap { action in
            action.comboLabel.map { (action, $0) }
        })
    }

    /// 设置里录了 / 清掉某个组合:旧组合的松开不会再来,先让进行中的按住收尾,再刷新展示。
    func hotkeyComboChanged() {
        hotkeys.releaseAll()
        refreshHotkeyLabels()
    }

    /// 设置里调确认阈值:保存并即时生效。
    func setHoldThreshold(ms: Int) {
        hotkeyPrefs.setHoldThresholdMs(ms)
        holdThresholdMs = hotkeyPrefs.holdThresholdMs
        hotkeys.reconfigure(hotkeyPrefs.engineConfig())
    }

    // MARK: - 快捷指令

    func refreshShortcuts() async {
        do {
            shortcutNames = try await shortcuts.listNames()
        } catch {
            shortcutNames = []
            shortcutResult = "快捷指令加载失败:\(describe(error))"
        }
    }

    func runShortcut(_ name: String) async {
        shortcutResult = "正在运行「\(name)」…"
        do {
            let started = Date()
            let output = try await shortcuts.run(name: name, input: nil)
            let seconds = Int(Date().timeIntervalSince(started))
            shortcutResult = output.isEmpty
                ? "「\(name)」完成(\(seconds)s)"
                : "「\(name)」完成(\(seconds)s):\(output.prefix(60))"
        } catch {
            shortcutResult = "「\(name)」失败:\(describe(error))"
        }
    }

    /// 事件地基的问题(加载路由表、日志库写不进、节点处理出错等):记日志并用状态浮窗提示
    private func describe(_ error: Error) -> String {
        (error as? ShortcutsError)?.description ?? error.localizedDescription
    }

}

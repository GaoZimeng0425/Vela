import AgentCore
import AudioIn
import CommonTools
import ComputerUse
import EventCore
import HotkeyCenter
import Memory
import Permissions
import Provider
import RemoteBridge
import ScreenContext
import SecretVault
import Session
import ShortcutsBridge
import Speaker
import StatusSurface
import SwiftUI
import TaskBoard
import Transcriber
import UsageStats

/// 依赖容器:全仓唯一允许引用具体实现做组装的地方(ADR-0001)。
@MainActor
final class AppEnvironment: ObservableObject {
    /// 数据根目录与旧数据搬迁在 `VelaApp.init` 里先做(用量统计等默认参数在 init 之前就会读盘;ADR-0020)
    static let shared = AppEnvironment()

    /// 状态浮窗经 menuUpdate 闭包回写、显示在点开菜单后第一行的状态(标题文案 + 随状态切换的 SF Symbol)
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
    /// 路由表加载器:只读 ~/.vela/routes.json(ADR-0064),监视热重载
    let routeLoader: RouteTableLoader
    let routeSettings: RouteSettingsModel
    /// Webhook、定时两个入口与两份配置的热重载
    let triggers: TriggerSources
    /// 「Webhook 与定时」设置页的数据(ADR-0035)
    let triggerSettings: TriggerSettingsModel
    /// 手机遥控的 Mac 端(ADR-0036):默认不监听,「手机」页的开关经 `phoneSettings` 控制它;别的代码只认 `RemoteServing`
    let remote: any RemoteServing
    /// 「手机」页的数据(ADR-0036 第 3.7 节):开关、配对二维码、在听的地址、连着的手机、换令牌
    let phoneSettings: PhoneSettingsModel
    /// 手机端对话的数据源(ADR-0036 第 3.3 节):消息列表折成契约的整份,对话服务经它取数
    let phoneConversation: PhoneConversationSource
    /// 手机遥控的命令数据源(ADR-0036 第 4 节):配置重读后作废它手里的 skill 候选
    let phoneCommands: PhoneCommandSource
    /// 定时的事做完后推给手机(ADR-0061):听主 Agent 每一轮收尾,判定了经推送流给各台手机;Mac 上不加系统通知
    let schedulePush: SchedulePushCoordinator
    /// 任务看板(ADR-0024 4.6):路由表上的 board 节点,状态由事件日志重放算出
    let taskBoard: TaskLedger
    /// 看板的启动流程(补发失败事件 → 从头重放 → 等重放完成)。第 6 步两类 agent 的适配器要 await 它的 value 之后再接上
    let taskBoardStartup: Task<TaskBoardStartup.Outcome, Never>
    /// 上次启动已提示过的「看板跳过的事件」序号(UserDefaults 键):历史坏事件不每次启动都弹
    private nonisolated static let notifiedRejectionKey = "taskBoard.notifiedRejectionSeq"
    /// 旧会话记录转换(ADR-0033 第 6 节)做过一次之后记在这里,以后启动不再转
    private nonisolated static let sessionUpgradeDoneKey = "session.upgrade0033Done"

    /// 旧会话记录转换的报告,在对话窗口里各占一行:转了多少场;没转成的每场一行(原样留着);警告每条一行。
    /// 没有什么可转的返回空
    nonisolated static func upgradeLines(_ report: SessionUpgradeReport) -> [String] {
        guard !report.items.isEmpty || !report.warnings.isEmpty else { return [] }
        let converted = report.items.count - report.failures.count
        var lines = ["旧版的对话记录已经换成新的保存方式:\(converted) 场,原来的文件挪进了 ~/.vela/sessions/\(SessionUpgrade.archiveDirName)"]
        for item in report.failures {
            let why = item.checks.values.compactMap { reason -> String? in
                if case .failed(let text) = reason { return text }
                return nil
            }.joined(separator: ";")
            lines.append("有一场旧记录没能转过来,原样留在 ~/.vela/sessions 里(\(item.sessionID)):\(why)")
        }
        lines += report.warnings.map { "转换旧记录时:\($0)" }
        return lines
    }

    /// 有效前台应用观察者(持有它才持续更新,闭包只强引用其内部 store)
    let frontmostTracker: FrontmostTracker
    /// AX 快照器(观察 / 工具 / 指点共用一张 ref 表;指点入口按屏幕点查元素用)
    let snapshotter: AXSnapshotter
    /// 主 Agent(ADR-0024 4.3):全机一份长期会话,用户唯一对话的那个;能自己动手,重活派出去
    let main: MainAgentRunner
    /// 念字:主 Agent 收尾时念的那一个,对话窗口「朗读这条」也用它(ADR-0059 第三批)——同一个,念新的那句时旧的自动停
    let speech = AVSpeechSynthesizerAdapter()
    /// 两类 Agent 的组装:干活 Agent 池、放行中心、入口、看板到消息列表的转交
    let agents: AgentAssembly
    /// 按住 Agent 热键:只管收音识别,说出的话作为事件进主 Agent
    let capture: UtteranceCapture
    /// 收音期间的指点(ADR-0019 P2):工具栏、覆盖窗、工具键的调度
    let pointing: PointingController
    /// 指点的那面(覆盖窗 + 工具栏):存住它,对话窗口那路的工具栏位置才接得进来(ADR-0049 真机反馈)
    private let pointingSurface: PointingSurface
    /// 停止、重新开始、发文字,以及 Esc 什么时候占着
    let commands: AgentCommands
    /// 状态浮窗按来源排先后:放行 > 收音 > 主 Agent > 空闲
    let statusArbiter: StatusArbiter
    /// 对话窗口的消息列表(语音与文字同一条对话,ADR-0021)
    let chatFeed: ChatFeed
    /// 各轮计时的共享对象(ADR-0036 留给第 4 步的注意 ③):对话窗口与远程适配器读同一份,窗口没开也照常量
    let turnClocks: TurnClockMonitor
    /// MCP 这一路的接线(ADR-0018):客户端、mcp.json 的读取、给每件 agent 配 MCP 工具;退出时收进程
    let mcp: MCPMounting
    /// skill 注入(ADR-0016 第 3 条):干活 Agent 开工时现读 ~/.vela/skills
    let skills: SkillMount
    /// MCP 的钩子(ADR-0028 第 12 节):读 ~/.vela/hooks.json,把规则挂到主 Agent 与每个干活 Agent 的事件实例上
    let hooks: HookMounting
    /// 插件(ADR-0045):启动时起开着的,/reload 时重扫,退出时收进程
    let plugins: PluginMounting
    /// 权限档与「始终允许」清单(ADR-0025):对话窗口上选档、设置页里撤销都经它;干活 Agent 读的是它手里的 `state`
    let permissionOptions: PermissionOptions
    /// 运行中重新加载配置(/reload):见 reloadConfiguration
    let configReloader: ConfigReloader
    /// 「Agent 配置」设置页的数据(ADR-0038):读四份配置、保存后重新加载
    let agentConfigSettings: AgentConfigSettingsModel
    /// 「插件」页的数据
    let pluginSettings: PluginSettingsModel
    /// 设置「模型」页的数据(ADR-0041)
    let modelSettings: ModelSettingsModel
    /// Coding Plan 的额度:顶栏显示,用完与恢复时提醒
    private let planQuota: PlanQuotaMonitor
    /// 待办到点提醒(ADR-0054):开关在「通用」页;通知上的按钮直接改待办账
    let todoReminders: TodoReminderCoordinator
    /// 待办交接的协调器(ADR-0056 第 10 条):看板的卡完成 / 失败 / 停止 → 待办自动勾掉或标「没办成」
    let todoHandoff: TodoHandoffCoordinator
    /// 待办的账(`~/.vela/todos.json`):工具与面板读写同一份,写盘广播接在它上面
    let todoStore: TodoFileStore
    /// 「日程」页的数据(ADR-0055):读不读系统日历、读哪几个、晨报开不开
    let calendar: CalendarSettingsModel
    /// 晨报(ADR-0055):每天一条系统通知,程序拼
    let morningBrief: MorningBrief
    /// 对话窗口(菜单栏项与全局热键开关)
    lazy var chatWindow: ChatWindowController = {
        let controller = ChatWindowController(
            feed: chatFeed, voice: chatVoice, clocks: turnClocks, permissions: permissionOptions, taskActions: agents.taskActions,
            commands: composerCommands, modelInfo: composerModel,
            attachmentImage: { [sessions] name, session in sessions.imageURL(name: name, session: session) },
            pointing: pointing, // 草稿批走同一路收指向(ADR-0049):胶囊浮出、工具键不启用
            nextOwner: { [weak self] in self?.agents.pins.nextOwner() ?? 0 },
            speak: { [speech] text in Task { await speech.speak(text) } }, // 「朗读这条」(ADR-0059 第三批)
            fork: { [commands] seq in Task { await commands.fork(afterReply: seq) } }, // 「从这里另开一条对话」(第四批)
            todoCapsule: todoCapsule, scheduleCapsule: scheduleCapsule, memoryCapsule: memoryPanel,
            usageToday: UsageTodayOffer { [weak self] in await self?.recountUsage() ?? [] },
            planQuota: planQuota
        ) { [weak self] text, attachments, pointed in
            self?.sendTyped(text, attachments: attachments, pointed: pointed)
        }
        // 胶囊的摆法(ADR-0049 第二轮真机反馈):窗口收起前所在屏的底部中央,离屏底与状态浮窗同距
        controller.capsulePlacer = { [pointingSurface] visible in
            pointingSurface.layoutCapsule(bottomCenterIn: visible, margin: ChatWindowController.capsuleBottomMargin)
        }
        // 胶囊开着也占 Esc(那一按 = 关胶囊回到对话窗口,不打断),开与关各叫一声 refreshEscape 重算占用。
        // escapeIntercept 带副作用(关胶囊、回窗口),只有全局 Esc 问它;停止钮与点按热键走 interruptAll
        commands.extraEscClaim = { [weak controller] in controller?.isPointingCapsuleOpen ?? false }
        commands.escapeIntercept = { [weak controller] in controller?.escapePressed() ?? false }
        controller.onCapsuleChanged = { [weak self] in self?.commands.refreshEscape() }
        controller.onOpenChanged = { [weak self] in
            self?.chatMini.refresh() // 中途关窗:在跑的这一轮出小卡;开窗收起
            self?.commands.refreshEscape()
        }
        controller.onFrontChanged = { [weak self] in self?.commands.refreshEscape() }
        return controller
    }()

    /// 对话小卡:对话窗口关着、打字的那一轮还在跑或收尾了还没看时出,点一下展开对话窗口
    lazy var chatMini = ChatMiniController(
        feed: chatFeed, questions: agents.questions,
        isRunning: { [main] in main.isTypedTurnRunning },
        isChatOpen: { [weak self] in self?.chatWindow.isOpen == true && !NSApp.isHidden },
        open: { [weak self] in self?.chatWindow.show() })

    /// 输入卡片底排的模型与思考强度:设置页存下后跟着换,在底排选了也存进同一处
    private let composerModel = ComposerModelInfo()

    /// 任务面板(菜单栏开关、换样式):干活 Agent 的任务卡单独放一处,能拖、能置顶、能关
    lazy var taskPanel: TaskPanelController = TaskPanelController(feed: chatFeed, actions: agents.taskActions)
    /// 待办面板(菜单栏、热键与对话窗口的待办胶囊开关,ADR-0056):看待办、点圈勾掉、「⋯」改与删、交给 Vela、拖卡换列(ADR-0065)。
    /// 默认关;上次开着的话启动时 `apply()` 照开
    lazy var todoPanel: TodoPanelController = {
        let controller = TodoPanelController(
            store: todoStore, board: taskBoard,
            handoffSend: { [weak self] text in self?.sendTyped(text) }, // 经对话发起,不由程序直接派(第 8 条)
            settleAfterRestore: { [todoHandoff] id in todoHandoff.settleAfterRestore(itemID: id) },
            schedule: (scheduleCapsule, triggerSettings), memory: memoryPanel)
        // 账写了一次盘就重读(与到点提醒的重排同一条广播,第 6 条)
        todoStore.addCommitObserver { [weak controller] _ in Task { @MainActor in controller?.refresh() } }
        // 对话窗口输入卡片上方的待办胶囊(2026-12-31 真机反馈)跟着账走:同一条广播;开工时先看一眼现在的账
        let capsule = todoCapsule
        capsule.update(todoStore.read().openCount)
        todoStore.addCommitObserver { [weak capsule] book in Task { @MainActor in capsule?.update(book.openCount) } }
        scheduleCapsule.toggle = { [weak controller] in controller?.toggle(.schedule) }
        memoryPanel.toggle = { [weak controller] in controller?.toggle(.memory) }
        return controller
    }()

    /// 那一粒待办胶囊:没做完的待办有几条,点一下开关面板的「待办」那一格
    lazy var todoCapsule: TodoCapsuleOffer = TodoCapsuleOffer(toggle: { [weak self] in self?.todoPanel.toggle(.todo) })

    /// 待办旁边的定时胶囊与面板「定时」那一格:有几条定时、各条下次什么时候
    let scheduleCapsule: ScheduleCapsuleOffer

    /// 定时旁边的记忆胶囊与面板「记忆」那一格
    let memoryPanel: MemoryPanelModel

    /// 对话窗口的语音输入按钮:收音走会话协调器,识别结果放进输入框;听写照记账(与热键同一本账)
    lazy var chatVoice: ChatVoiceInput = ChatVoiceInput(
        transcriber: transcriber, coordinator: coordinator,
        onText: { [weak self] text in self?.chatWindow.insertDictation(text) },
        onError: { [weak self] message in self?.chatFeed.addNotice(message) },
        stats: stats)
    /// 会话附件目录里那张图的位置(对话窗口气泡的缩略图用)
    private let sessions: AgentSessions
    /// 模型用量的每日账(ADR-0071):设置「用量」页看它
    let usageDays: UsageDays
    let longTerm: LongTermMemory
    /// 每晚的梦境(ADR-0068)
    let dreamer: Dreamer
    /// 这段文字写盘时会不会被抹密钥改掉(附件路径发出前据此换干净链接)
    private let pathAltered: @Sendable (String) -> Bool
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
                levelMeter: .microphone // 对话窗口语音按钮的波形读这里
            ),
            finalizer: SystemFinalDraft() // 工单 03:终稿=系统定稿直通;重解码后端(whisper/NemoNoise/云端)按票换入
        ),
        injector: any TextInjecting = TextInjector(),
        status: (any StatusPresenting)? = nil,
        permissions: PermissionCenter = PermissionCenter(),
        dictation: (any SessionMode)? = nil,
        sound: any FeedbackSounding = NSSoundFeedback(),
        stats: any UsageStatsRecording = JSONUsageStatsStore(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner(),
        modelKeychain: any KeychainStoring = SecItemKeychainStore(service: ModelKeyStore.service),
        configKeychain: any KeychainStoring = SecItemKeychainStore(service: ConfigSecrets.service),
        sessionKeychain: any KeychainStoring = SecItemKeychainStore(service: SessionSecretStore.service),
        pairingKeychain: any KeychainStoring = SecItemKeychainStore(service: KeychainTokenStore.service)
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
        var livePanel: StatusPanelController?
        if let status {
            presenter = status
        } else {
            // 闭包体内取 shared(调用期求值,init 已完成;不得在捕获列表里求值,会递归)
            let panel = StatusPanelController(menuUpdate: { update in
                AppEnvironment.shared.menuTitle = update.title
                AppEnvironment.shared.menuIcon = update.icon
            })
            livePanel = panel
            presenter = panel
        }
        self.status = presenter
        let statusArbiter = StatusArbiter(panel: presenter)
        self.statusArbiter = statusArbiter
        let captureStatus = statusArbiter.presenter(for: .capture)
        self.permissions = permissions
        // 屏幕上下文:AX 快照器由传感器(采快照、刷新 ref 表)与工具(按 ref 操作)共享同一实例
        // 有效前台应用(工单 22):前台是 Vela 自己(如设置窗口)时,观察 / 门控 / 截图
        // 都回退到最近激活的他应用,且永不向自身进程发 AX 读——曾把 SwiftUI 拖下主线程崩溃
        let frontmostTracker = FrontmostTracker()
        self.frontmostTracker = frontmostTracker
        let screenCapturer = ScreenCaptureKitCapturer(frontmost: frontmostTracker.effectiveFrontmost)
        // 动作目标(ADR-0021 第 4 条 2026-12-14 改正):观察、find_control、确认门控、前台守卫、状态块里的前台
        // 都经这一个解析——任务有目标就以它为准(不管 Vela 在不在前台),否则用户指的这批的应用(ADR-0051,
        // PointingPins 钉一批时写),最后才是 Vela 以外最近在前台的应用
        let pointedApp = PointedAppBox()
        let actionTarget = ActionTarget(recent: frontmostTracker.effectiveFrontmost, pointed: { pointedApp.value })
        let snapshotter = AXSnapshotter(frontmost: frontmostTracker.effectiveFrontmost, target: actionTarget)
        self.snapshotter = snapshotter
        // 模型(ADR-0011 方案 B):决策 = 文本模型看 AX 观察;视觉 = look 工具按需看截图。
        // 供应商与选了哪个来自设置(ModelConfigStore,ADR-0041),key 按地址来源取(ModelKeyResolver);
        // 对外是两个固定的转发对象,设置里改了下一次请求就用新的。解析器一建就取走 ZAI_API_KEY(ADR-0040),钥匙串里有 key 也照取
        let modelKeys = ModelKeyResolver.live(keychain: modelKeychain)
        // 密钥不进模型(ADR-0040):每个模型客户端都套一层,发出去之前把认出来的密钥换成引用;工具执行时再换回真值
        let sessionSecrets = SessionSecretStore(counterFile: VelaHome.url("secret-counter"), keychain: sessionKeychain)
        let secrets = SecretMasker(vault: KeychainVault(store: sessionSecrets), restore: { sessionSecrets.restore() })
        let configSecrets = ConfigSecrets(store: configKeychain, onValue: { secrets.watch($0) })
        let models = ModelAssembly(defaults: .standard, keys: modelKeys, watch: { secrets.watch($0) },
                                   wrapping: { MaskingModel(inner: $0, masker: secrets) })
        let brainModel = models.brain
        let zaiKey = models.zaiKey
        // 状态块(2026-11-10):会话级已知事实(已知应用/前台轨迹/已发现元素),
        // 工具回执写入、每轮现画 <vela:ctx> 经 runtimeContext 沉到请求尾部——电脑操作的干活 Agent 与工具注册表共用同一份
        let contextState = ContextState()
        // 事件地基的问题怎么告诉用户(下面建会话核心就要用)
        let notice = EventProblemNotice { text in
            Task { @MainActor in AppEnvironment.shared.statusArbiter.notice(text) } // 有人在说话就不盖,事后补显示
        }
        // 配置读坏了、钥匙串读失败、地址非法
        models.problems.forEach { notice.announce(.error($0, area: .node)) }
        // 跑脚本的沙箱(ADR-0025 二期·甲)套不上时:记一行调试日志 + 状态浮窗报一次
        let scriptSandboxAnnounce: @Sendable (String) -> Void = { text in
            DebugLog.write("ScriptSandbox \(text)")
            notice.announce(.error(text, area: .node))
        }
        // 权限档与「始终允许」清单(ADR-0025):都在启动时读一次,档位接着用上次选的(读盘在主线程上同步做,
        // 文件很小),有问题就按没有清单处理并提示。清单以后变了由 PermissionOptions 落盘
        let permissionStore = AlwaysAllowStore(url: VelaHome.url("always-allow.json"))
        let loadedRules = permissionStore.load()
        let permissionMode = PermissionModeStore(defaults: .standard)
        let permissionState = PermissionState(mode: permissionMode.load(), alwaysRules: Set(loadedRules.rules),
                                              definitions: loadedRules.definitions, choices: loadedRules.choices)
        // 设置页与审批卡上记下的可写目录,每条命令现读
        let grantedFolders: @Sendable () -> [String] = { SandboxFolders.granted(in: permissionState.alwaysRules) }
        // 带到前面过的应用(ADR-0015 第 6 条):全机一份,open_app 记、两类 Agent 的门控查
        let shownApp = ShownMark(recentFront: { frontmostTracker.effectiveFrontmost()?.pid })
        // 看图的用量不进会话记录,发完当场记进每日账
        let usageDays = UsageDays(url: VelaHome.url("usage-days.json"))
        self.usageDays = usageDays
        let vision = MeteredModel(inner: models.vision) { [runtime = models.runtime] usage in
            let model = runtime.visionModelName ?? ""
            Task { await usageDays.add(usage, model: model, use: .vision) }
        }
        // 工具注册表(九个动作工具 + wait_script、stop_script + look);打字走 TextInjector 三级回落
        let toolRegistry = ToolRegistry(
            typing: TextInjectorTyping(injector: injector),
            poster: EscapeYieldingPoster { body in await SessionEscape.yieldDuring(body) }, // Agent 按 Esc 时让出打断键
            elements: snapshotter, shortcuts: shortcuts,
            scripts: SecretScripts(masker: secrets, shell: ShellScriptRunner(announce: scriptSandboxAnnounce, granted: grantedFolders)),
            vision: vision, screenshot: { await screenCapturer.screenshot() },
            finder: { await snapshotter.findControls(matching: $0) }, // 票 D1:定向查询
            context: contextState,
            // 动作默认在后台做;明说要前台(放行过)的,先等用户停手、把动作目标切过来(ADR-0015 第 6 条)
            foreground: .live(target: actionTarget),
            background: LiveBackgroundActions(),
            appScreenshot: { await screenCapturer.screenshot(ofApp: $0) },
            shown: shownApp,
            web: { WebSettings().provider(for: $0) }) // 联网(ADR-0048):每次调用现读选了哪家
        // 参数里的引用在门控里面、动手前一刻换成真值(挂上来的 MCP 工具由 MCPMounting 同样包一层)
        // 没有能看图的模型时 look / read_image 从目录里拿掉;设置里配上了下一次开工就有
        let workerTools = SecretResolvingTools(inner: models.gated(toolRegistry), masker: secrets)
        // 会话核心(ADR-0033):~/.vela/sessions 下一场会话一个 JSONL——主 Agent 的对话、干活任务、听写都在这里;
        // 保留 30 天,原始录音只留 7 天。目录建不出来时退回不落盘的一套(这次启动的对话不会保存),照常启动
        let sessionsRoot = VelaHome.url("sessions")
        let reportSessionProblem: @Sendable (String) -> Void = { text in
            FileHandle.standardError.write(Data("[vela-session] \(text)\n".utf8)) // 不看调试开关:丢记录要能被看见
            notice.announce(.error(text, area: .storage))
        }
        let sessions: AgentSessions
        do {
            // 会话记录落盘前抹密钥(ADR-0024 4.9 第 13 条同一套规则,ADR-0033 第 12 节):只在写盘这一处
            sessions = try AgentSessions(root: sessionsRoot, warnings: reportSessionProblem, textRedactor: { secrets.redactForDisk($0) })
        } catch {
            reportSessionProblem("会话目录建不出来,这次启动的对话不会保存:\(error)")
            sessions = AgentSessions()
        }
        self.sessions = sessions
        self.pathAltered = { secrets.redactForDisk($0) != $0 }
        // 主 Agent 的记忆(ADR-0024 4.9):~/.vela/memory/ 下的 Markdown,进备份、不过期。会话清理前先对一遍记忆(先补后删,4.9 第 9 条)
        let memory = MemoryStore(directory: VelaHome.url("memory"))
        let longTerm = LongTermMemory(directory: memory.directory) // USER.md 与 MEMORY.md(ADR-0068)
        self.longTerm = longTerm
        memoryPanel = MemoryPanelModel(store: memory, longTerm: longTerm)
        // 翻记录的全文检索(ADR-0053):~/.vela/search.sqlite,查询前对账、可随时删了重建(库现开,删了下次搜索自动重开)
        let history = HistorySearch(url: VelaHome.url("search.sqlite"), store: memory, sessions: sessions)
        let memoryArchiver = MemoryArchiver(store: memory)
        // 任务看板(ADR-0024 4.6):路由表上的 board 节点,状态由事件日志重放算出;对账时据它分辨在跑的任务
        let taskBoard = TaskLedger(appSource: BuiltinRoutes.appSource)
        let ensureArchived: @Sendable (ArchiveCollector) -> Set<String> = { memoryArchiver.ensureArchived($0, board: taskBoard) }
        // 首次启动:旧格式的会话记录转成事件日志(ADR-0033 第 6 节),主 Agent 接回上一场对话之前做完。只做一次(做过记在偏好里);
        // 转换器自己幂等,提交做到一半的下次启动由它的恢复例程接着做——所以开关等这一轮收尾了才落。
        // 报告的警告与没转成的场次在对话窗口各占一行(`upgradeLines`)
        let defaults = UserDefaults.standard
        let upgrade: Task<[String], Never>
        let persisted = sessions.persistence != nil
        if persisted && !defaults.bool(forKey: Self.sessionUpgradeDoneKey) {
            upgrade = Task.detached { () -> [String] in
                do {
                    let report = try await SessionUpgrade.run(journalRoot: sessionsRoot)
                    if report.settled {
                        defaults.set(true, forKey: Self.sessionUpgradeDoneKey)
                    } else {
                        reportSessionProblem("旧会话记录的转换没收尾(有做到一半的提交),下次启动接着做")
                    }
                    return Self.upgradeLines(report)
                } catch {
                    reportSessionProblem("旧会话记录没能转换,下次启动再试:\(error)")
                    return []
                }
            }
        } else {
            upgrade = Task { [] }
        }
        let dictationMode = dictation ?? DictationFlow(
            transcriber: transcriber, injector: injector, status: captureStatus,
            sound: sound, stats: stats, sessions: sessions
        )
        // 事件地基(ADR-0023):日志库 + 路由表 + EventHub。加载时按任务协议的规则校验(TaskRouteRules)。
        // VELA_EVENT_DEMO=1 时启动数秒后注入一个 demo tick(无人接 → 只记录不唤醒),验证日志库管道。
        // 闭包体内取 shared(调用期求值;init 里报的问题等 init 完成后才在主线程上显示)
        let reportEventProblem: @Sendable (EventCoreProblem) -> Void = { notice.report($0) }
        // 用户定义的干活 Agent(~/.vela/agents,ADR-0016 第 1 条):启动时读一次,内建的加用户的,同名覆盖内建的。
        // 要在建路由表之前读:校验规则与 routes.json 的增删都按这份清单。
        // 同一个目录里的 main.json 是主 Agent 的配置(ADR-0037):默认不挂 MCP、不整篇引用 skill
        let agentStore = AgentProfileStore.load(from: VelaHome.url("agents"))
        let workerProfiles = agentStore.profiles
        let mainProfile = agentStore.main
        agentStore.problems.forEach { DebugLog.write("Agent 配置:\($0)") }
        if let first = agentStore.problems.first {
            let rest = agentStore.problems.count > 1 ? "(另有 \(agentStore.problems.count - 1) 处,见日志)" : ""
            notice.announce(.error("agents 目录里有 \(agentStore.problems.count) 处问题,相应的文件没采用:\(first)\(rest)", area: .routeTable))
        }
        // MCP 客户端(ADR-0018)与 skill 注入(ADR-0016 第 3 条):每件任务开工时现读 mcp.json 与 ~/.vela/skills。
        // 出了事记日志并用状态浮窗提示(同类 30 秒内只弹一次)
        let mcp = MCPMounting(configURL: VelaHome.url("mcp.json"),
                              namedVariables: zaiKey.map { [APIKeys.zaiVariable: $0] } ?? [:],
                              secrets: configSecrets,
                              openLoginPage: { url in await MainActor.run { NSWorkspace.shared.open(url) } },
                              wrapping: { SecretResolvingTools(inner: $0, masker: secrets) }) { text in notice.announce(.error(text, area: .node)) }
        let skills = SkillMount(directory: VelaHome.url("skills")) { text in notice.announce(.error(text, area: .node)) }
        self.mcp = mcp
        self.skills = skills
        // MCP 的钩子(ADR-0028 第 12 节):与 MCP 工具共用同一个客户端、同一份 mcp.json;出了事记日志并用状态浮窗提示
        let hooks = HookMounting(configURL: VelaHome.url("hooks.json"), client: mcp.client, mcpConfig: { mcp.loadConfig() },
                                 announce: { text in notice.announce(.error(text, area: .node)) })
        self.hooks = hooks
        let workerKinds = workerProfiles.map(\.id)
        // 路由表只读 ~/.vela/routes.json(ADR-0064);应用没开时增减过的干活 Agent,先写进去再读
        let routeSync = RouteSync(home: VelaHome.root)
        routeSync.run(kinds: workerKinds)
        let routeLoader = RouteTableLoader(
            userTableURL: VelaHome.url("routes.json"),
            rules: BuiltinRoutes.routeRules(for: .empty, workers: workerKinds, dormant: routeSync.dormant(workerKinds)).all)
        self.routeLoader = routeLoader
        // 入口配置(triggers.json)与路由表共用一条重载队列(TriggerSources):启动时先读路由表,被采用再读入口配置;
        // hub 要拿表构造,这一次在主线程上同步读(与原先 routeLoader.reload() 同口径:监视器未开、队列空,只等读盘),
        // 之后的变动都经监视器在后台队列上重读
        let triggerReloader = TriggerRouteReloader.make(routes: routeLoader, triggersURL: VelaHome.url("triggers.json"),
                                                        workerKinds: workerKinds, sync: routeSync)
        let startupLoad = triggerReloader.reloadRoutes()
        let initialTable = routeLoader.current
        do {
            // 外来的事件先把认出来的密钥换成引用(ADR-0040),节点读回的就是引用;落库时再抹一遍兜底(ADR-0023 第 11 节):
            // 只看长相的裸长串、金库存不进去的,盘上是占位符。旧数据不回溯。
            let eventStore = try EventStore(url: VelaHome.url("events.sqlite"), textRedactor: { secrets.redactForDisk($0) },
                                            programFields: TaskRouteRules.programFields)
            self.eventHub = EventHub(store: eventStore, routes: initialTable, onProblem: reportEventProblem,
                                     preparing: { await secrets.mask($0) })
        } catch {
            // 不拿内存库兜底:没落盘就不投递。hub 照常构造,但所有事件拒收并报错
            reportEventProblem(.error("事件日志打不开,事件不会被处理:\(error)", area: .storage))
            self.eventHub = EventHub(unavailable: "\(error)", routes: initialTable, onProblem: reportEventProblem)
        }
        // 任务看板:补发上次没跑完的任务的失败事件 → 看板从头重放(ADR-0024 4.6 第 6 条)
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
        // 记录目录不进 Time Machine 备份:保留期管不到备份里的副本。保留期清理:启动时等看板重放完再对账
        // (重放到一半的卡看着像没结束,会被当成在跑或照记录补);之后每天清一次(菜单栏应用常驻不重启,
        // 只在启动时清录音会远超 7 天)
        let launchedAt = Date()
        Task.detached { [taskBoardStartup, upgrade] in
            AttachmentStore.phoneIncoming.clearLeftovers(before: launchedAt) // 手机上次传来、没随话发出的(ADR-0036 第 7 节)
            _ = await taskBoardStartup.value
            _ = await upgrade.value
            sessions.excludeFromBackup()
            await usageDays.recount(from: sessions) // 清掉之后就数不着了
            await sessions.prune(ensureArchived: ensureArchived)
            AttachmentStore.standard.prune()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86_400))
                await usageDays.recount(from: sessions)
                await sessions.prune(ensureArchived: ensureArchived)
                AttachmentStore.standard.prune()
            }
        }
        // 两类 Agent(ADR-0024 第 6 节第 6 步):干活 Agent 一次性;主 Agent 是全机一份的长期会话,两类都能动手,
        // 用什么工具由各自的配置定(ADR-0037)——主 Agent 默认全给,不挂 MCP。
        // 启动顺序(4.6 第 6 条):看板重放完 → 干活 Agent 的适配器 → 主 Agent 的适配器 → 入口收新事件(AgentAssembly.start)
        let chatFeed = ChatFeed(contextWindow: models.contextWindow) // 顶栏容量条的分母(ADR-0026 第 3 节)
        self.chatFeed = chatFeed
        // 各轮的计时(ADR-0036):订阅列表、合并到下一拍再 track,窗口没开也照常量;远程适配器读同一份
        let turnClocks = TurnClockMonitor()
        turnClocks.observe(chatFeed)
        self.turnClocks = turnClocks
        let approvals = TaskCardApprover(status: statusArbiter.presenter(for: .approval)) // 放行挂任务卡;恰好一件在等时浮窗也出按钮
        // 问人中心(ADR-0063):主 Agent 拿不准时问卡盖住输入卡片、同时出在浮窗上,等 30 分钟(与放行同一时限);手机连着时也能答(ADR-0070)
        let questions = QuestionCenter(status: statusArbiter.presenter(for: .question))
        let askUser = AskUserTool(center: questions)
        // 手机遥控的放行服务(ADR-0036 第 3.5 节):挂出的卡经放行器的 onPending / onSettled 推给各台手机,回答按请求编号、先到者生效
        let phoneApprovals = PhoneApprovalSource.wired(approvals: approvals, ledger: taskBoard)
        let phoneQuestions = PhoneQuestionSource.wired(questions: questions)
        // 手机推送的数据源(ADR-0061):定时的事做完后推一条;判谁做完在下面主 Agent 建好之后接
        let phonePush = PhonePushSource.wired()
        permissionMode.follow(permissionState)
        let permissionOptions = PermissionOptions(state: permissionState, store: permissionStore)
        permissionOptions.onProblem = { [chatFeed, statusArbiter] text in
            chatFeed.addNotice(text)
            Task { @MainActor [statusArbiter] in statusArbiter.notice(text) } // 有人在说话就不盖,事后补显示
        }
        self.permissionOptions = permissionOptions
        mcp.guardConsent(permissionState) // 放在落盘接好之后:这里撤掉的要写回去
        if let problem = loadedRules.problem {
            chatFeed.addNotice(problem)
            notice.announce(.error(problem, area: .storage))
        }
        // 文本优先:观察平时不带图;只有用户指点的截图(PointingScreenshots)在下一次观察带一次。
        // 快照器经动作目标看(任务有目标就看目标),与动作对同一个应用
        let pointingScreenshots = PointingScreenshots()
        let workerSensors = MaskingSensor(
            inner: ScreenSensor(snapshot: { await snapshotter.capture() },
                                screenshot: { [pointingScreenshots] in await pointingScreenshots.take() }),
            masker: secrets) // 入账之前就换,会话记录里也没有真值
        // 用电脑的那一套:主 Agent 与干活 Agent 同一份接线(ADR-0037)。屏幕占用登记全机只有这一个
        let desktop = DesktopAccess(
            sensors: workerSensors, context: contextState,
            // 门控按这次调用的落点应用判(终端回车等;带 ref 按元素属主,与前台守卫同一个结果)
            frontmostBundleID: { actionTarget.bundleID ?? "" },
            frontmostName: { frontmostTracker.effectiveFrontmost()?.localizedName }, // 前台轨迹:系统真实前台(排除 Vela)
            targetName: { actionTarget.name }, // 状态块另列动作目标
            landingName: { actionTarget.landingName }, // 要前台时卡上写的那个应用(与门控、守卫同一个落点)
            landing: { LandingExecutor(inner: $0, target: actionTarget, elements: snapshotter) },
            drivesScreen: { ScreenTools.drivesScreen($0) },
            occupancy: ScreenLockMonitor.occupancy(), // 锁着时谁都动不了屏幕(ADR-0073)
            landingPID: { actionTarget.current().app?.pid }, shown: shownApp,
            // 高危规则认这次会按到的控件名(ADR-0025 第 9 节)
            landingControls: { actionTarget.controls(for: $0, elements: snapshotter) },
            onForeground: { event in // 前台开始用、用完了告诉用户
                Task { @MainActor in ForegroundNotice.report(event, status: statusArbiter, feed: chatFeed) }
            })
        // 后台命令(ADR-0039):每件任务、主 Agent 的每一轮各一份登记处,run_script 放后台的命令记在这里,结束时全部终止
        let makeScripts: @Sendable () -> any BackgroundScripting = {
            ScriptJobs(runner: SecretScripts(masker: secrets, shell: ShellScriptRunner(announce: scriptSandboxAnnounce, granted: grantedFolders)))
        }
        // 内建的加用户定义的(ADR-0016 第 1 条)。挂了 MCP server 的,工具目录后面接上它的 MCP 工具;
        // 引用了 skill 的,开工时把那几篇拼进系统提示词
        // 一份 profile 建一个干活 Agent:启动时建一批,/reload 时按新配置再建(ConfigReloader)
        let makeWorker: @MainActor (AgentProfile) -> any WorkerRunning = { profile in
            if let external = profile.external {
                return ExternalAgentRunner(profile: profile, command: external, approvals: approvals, permissions: permissionState,
                                           sessions: sessions, version: AppVersion.runningApp.version, locate: ExternalAgentRunner.locateInShell)
            }
            let choice = AgentModelChoice(profile)
            return WorkerAgentRunner(
                profile: profile, occupancy: desktop.occupancy, model: models.runtime.model { choice },
                tools: mcp.tools(for: profile, local: workerTools),
                sensors: desktop.sensors, approvals: approvals, permissions: permissionState,
                frontmostBundleID: desktop.frontmostBundleID, landing: desktop.landing,
                sessions: sessions, modelName: models.runtime.modelName(for: choice),
                frontmostName: desktop.frontmostName, targetName: desktop.targetName, landingName: desktop.landingName,
                context: desktop.context,
                // 干活 Agent 也做摘要(运行不设步数上限,长任务会到那一步),开头的任务说明原样留着
                compactor: models.runtime.compactor(for: .worker) { choice },
                // 引用的 skill 开工时现读,拼在系统提示词后面(ADR-0016 第 3 条)
                skillText: { names in await skills.prompt(named: names) },
                // 重试期间浮窗写明「模型连不上,第 N 次重试」(ADR-0026 4.1):排最低一路,不盖收音、主 Agent 与放行
                status: statusArbiter.presenter(for: .workerRetry),
                // MCP 的钩子(ADR-0028 第 12 节):这件任务开工时挂在内建挂钩后面
                mountHooks: { events in await hooks.mount(events) },
                backgroundScripts: makeScripts, userProfile: UserProfileContext(longTerm: longTerm),
                drivesScreen: desktop.drivesScreen, landingPID: desktop.landingPID, shown: desktop.shown,
                landingControls: desktop.landingControls, onForeground: desktop.onForeground)
        }
        let workers = workerProfiles.map(makeWorker)
        // 按 agent 配的模型(ADR-0047):主 Agent 的配置运行中会换,选择记在 runtime 里
        models.runtime.mainChoice = AgentModelChoice(mainProfile)
        chatFeed.setContextWindow(models.runtime.contextWindow(for: models.runtime.mainChoice))
        models.runtime.problems(for: [mainProfile] + workerProfiles).forEach { notice.announce(.error($0, area: .node)) }
        HomeSeed.startupFailure.map { notice.announce(.error("用户目录初始化没做完,下次启动再试:\($0)", area: .storage)) }
        // 翻记录与改长期记忆(4.9 第 3 条、ADR-0068):记忆 + 干活 Agent 的会话记录(按任务号给原文)。
        // 待办的账先建:`dispatch_task` 带待办编号时在它上面验与记交接(ADR-0056 第 9 条)
        let todoStore = TodoFileStore(url: VelaHome.url("todos.json"))
        let mainTools = AgentAssembly.mainTools(routes: initialTable, board: taskBoard, skills: skills.mainAgent,
                                                memory: MemoryAccess(store: memory, sessions: sessions, history: history, longTerm: longTerm),
                                                profiles: workerProfiles, todo: todoStore)
        // 主 Agent 与电脑操作干活 Agent 同一套执行工具(带填密钥真值、按有没有视觉模型过滤),外加它自己那几个;
        // 它自己那几个不填真值:派活说明里留着引用,干活 Agent 动手时才换
        mainTools.conversations = permissionState.conversations // 派出去的任务沿用当前这场的同意
        // 别处同意了同一类:挂着的那张卡收掉、重新裁决
        permissionState.conversations.onChange { Task { @MainActor in approvals.recheckCovered() } }
        permissionState.onChange { _ in Task { @MainActor in approvals.recheckCovered() } }
        // 两个入口(Webhook、定时)按入口配置开起来、随它热重载;入口源等两类 Agent 接好之后才开(TriggerSources)
        let routeTableName = routeLoader.userTableName
        let triggers = TriggerSources(
            reloader: triggerReloader, hub: eventHub,
            notices: .init(routeLoad: { load in
                notice.reportLoad(load, tableName: routeTableName)
                DebugLog.write("路由表已重新加载(\(load.origin)):\(load.table.nodes.count) 个节点,\(load.table.routes.count) 条路由")
            }, problem: { notice.announce($0) }, message: { [chatFeed] text in chatFeed.addNotice(text) }),
            stateURL: VelaHome.url("schedule-state.json"), secrets: configSecrets)
        self.triggers = triggers
        self.triggerSettings = TriggerSettingsModel.live(triggers: triggers) // 接在启动那一次 report 之前
        // 对话窗口的定时胶囊:定时那边每看完一遍就重算
        let scheduleCapsule = ScheduleCapsuleOffer(snapshot: { triggers.scheduleSnapshot() })
        triggers.observeSchedules { [weak scheduleCapsule] in scheduleCapsule?.refresh() }
        self.scheduleCapsule = scheduleCapsule
        // 定时工具只给主 Agent(ADR-0046):建与改经 EventHub 交给定时节点
        let scheduleTools = ScheduleTools(handle: { mainTools.currentHandle }, snapshot: { triggers.scheduleSnapshot() })
        // 待办工具只给主 Agent(ADR-0052):记、改、删要这一轮有用户的话。账每写一次盘,到点提醒整批重排(去抖在协调器里)、
        // 面板跟着刷新(两处都接在写盘广播上,ADR-0056 第 6 条)
        let todoReminders = TodoReminderCoordinator(store: todoStore, center: SystemReminderCenter(), defaults: .standard)
        todoStore.addCommitObserver { _ in Task { @MainActor in todoReminders.bookChanged() } }
        self.todoReminders = todoReminders
        self.todoStore = todoStore
        // 待办交接的协调器(ADR-0056 第 10 条):看板重放完接上(在 AgentAssembly.start 里),
        // 卡完成 / 失败 / 停止 → 待办自动勾掉或标「没办成」,在对话里说一声(一行、不多开一轮)
        let todoHandoff = TodoHandoffCoordinator(store: todoStore, board: taskBoard, say: { [chatFeed] text in
            Task { @MainActor in chatFeed.addNotice(text) }
        })
        self.todoHandoff = todoHandoff
        // 任务极快结束的窄缝:派出后交接刚记上,卡已结束的话当场补一次收尾(评审建议 6)
        mainTools.settleHandoffAfterDispatch = { [todoHandoff] id in todoHandoff.settleAfterRestore(itemID: id) }
        let todoTools = TodoTools(store: todoStore, userInputs: { mainTools.userInputs() })
        // 日程(ADR-0055):读系统日历、晨报与工具(看的两个、写的三个),开关在「日程」页;接线在 CalendarAssembly。
        // 写的三个只认这一轮用户亲自说的话,与待办同一个来源
        let calendarParts = CalendarAssembly.make(todos: todoStore, notifications: SystemReminderCenter(), userInputs: { mainTools.userInputs() })
        self.calendar = calendarParts.settings
        self.morningBrief = calendarParts.brief
        let mainLocal = AgentAssembly.mainLocalTools(own: mainTools, execution: workerTools, schedule: scheduleTools, todo: todoTools,
                                                     calendar: [calendarParts.tools, calendarParts.writes], ask: askUser)
        let plugins = PluginMounting.live(hub: eventHub, secrets: secrets, keychain: configSecrets,
                                          permissions: permissionState) { [chatFeed] text in
            Task { @MainActor in chatFeed.addNotice(text) }
        }
        self.plugins = plugins
        pluginSettings = PluginSettingsModel(plugins: plugins)
        // 主 Agent 的工具目录:挂了插件的,发事件、查事件两个工具接在它本机那几个前面(换配置时照这个重算)
        let mainCatalog: @MainActor (AgentProfile) -> any ToolExecuting = { profile in
            plugins.tools(for: profile, local: mainLocal, caller: .main, handle: { mainTools.currentHandle })
        }
        let main = MainAgentRunner(
            profile: mainProfile,
            // 与干活 Agent 同一个接法:配置里挂了 MCP server 的,工具目录后面接上它的 MCP 工具,每轮开头按需拉起
            model: models.runtime.model { [runtime = models.runtime] in runtime.mainChoice },
            tools: mcp.tools(for: mainProfile, local: mainCatalog(mainProfile)),
            status: statusArbiter.presenter(for: .mainAgent), sound: sound,
            tts: speech,
            sessions: sessions, // 会话核心;重启后从这里接回上一场对话(ADR-0033 第 11.6 节)
            modelName: models.runtime.modelName(for: models.runtime.mainChoice), feed: chatFeed,
            context: PermissionAwareContext( // 请求尾部现画在途任务(4.3 第 6 条)与今天的待办(ADR-0052);不是标准档时再带一句权限档(ADR-0025)
                base: JoinedRuntimeContext(parts: [InFlightTasksContext(board: taskBoard), TodoTailContext(store: todoStore)]),
                permissions: permissionState),
            memoryCatalog: MemoryCatalogContext(store: memory, longTerm: longTerm), // 长期记忆(ADR-0068)与记忆目录(4.9 第 10 条)
            skillCatalog: mainTools.skills, // skill 目录(ADR-0030)
            compactor: models.runtime.compactor(for: .main) { [runtime = models.runtime] in runtime.mainChoice },
            // 配置里整篇引用的 skill 开头现读,接在系统提示词后面(ADR-0016 第 3 条)
            skillText: { names in await skills.prompt(named: names) },
            // 调 MCP 工具的放行与干活 Agent 同一个放行中心(挂在主 Agent 名下,ADR-0037);权限档每一轮都套
            approvals: approvals, permissions: permissionState,
            // MCP 的钩子(ADR-0028 第 12 节):每轮开头挂;规则表换了版就摘掉重挂
            mountHooks: { events in await hooks.mount(events) },
            // 设置「日程」页打开了读日历,系统提示词才多一段日程的说明(ADR-0055)
            calendarEnabled: { calendarParts.settings.canRead },
            desktop: desktop,
            loadsToolsOnDemand: { [runtime = models.runtime] in runtime.loadsToolsOnDemand(for: runtime.mainChoice) },
            backgroundScripts: makeScripts)
        main.seesImages = { [models] in models.runtime.seesImages(for: models.runtime.mainChoice) }
        dreamer = Dreamer.live(store: memory, longTerm: longTerm, sessions: sessions, models: models.runtime, usageDays: usageDays,
                               feed: chatFeed, isBusy: { [weak main, taskBoard] in
                                   main?.isRunning == true || taskBoard.allCards.contains { !$0.column.isFinished }
                               })
        dreamer.onFinished = { [weak memoryPanel] in memoryPanel?.refresh() }
        self.main = main
        // 问卡与放行卡同一条规矩(ADR-0060、ADR-0063):用户的话先到、调用后到的让路,不挂卡;语音开的轮卡挂出来时把问句念一次
        askUser.yields = { [weak main] in main?.hasUnreadUserWords ?? false }
        questions.observe { [weak main] in if case .asked(let card) = $0 { main?.questionAsked(card) } }
        let planQuota = PlanQuotaMonitor.live(models: models) { [statusArbiter] in statusArbiter.inform($0) }
        self.planQuota = planQuota
        // 设置页存下就换上:下一次请求用新的客户端,在途的用旧的跑完
        modelSettings = models.settings(announce: { notice.announce(.error($0, area: .node)) },
                                        changed: { [weak chatFeed, composerModel] runtime in
                                            chatFeed?.setContextWindow(runtime.contextWindow(for: runtime.mainChoice))
                                            composerModel.update(runtime.config, main: runtime.mainChoice)
                                            Task { await planQuota.refresh() }
                                        })
        composerModel.follow(models.runtime, select: { [modelSettings] ref in
            guard !modelSettings.setDecision(ref) else { return }
            notice.announce(.error(modelSettings.problem ?? "模型没换成,设置没存下", area: .node))
        }, changed: { [weak chatFeed, runtime = models.runtime] in
            chatFeed?.setContextWindow(runtime.contextWindow(for: runtime.mainChoice))
        })
        composerModel.openSettings = { Self.settingsOpener.open(at: .models) }
        let agents = AgentAssembly(.init(
            hub: eventHub, board: taskBoard, feed: chatFeed, main: main, tools: mainTools, workers: workers,
            approvals: approvals, questions: questions, sessions: sessions, mcp: mcp, plugins: plugins, upgrade: upgrade,
            releasePointing: { snapshotter.releasePointing($0) }, // 按批放:全收尾时 PointingPins 把已交出的批逐个放掉
            pointedApp: pointedApp,
            // 所指的应用(ADR-0051):按 ref 查元素属主的进程,还在运行才有
            appOfRef: { ref in
                guard let pid = snapshotter.element(for: ref)?.ownerPID else { return nil }
                return FrontmostApp.live(pid: pid)
            },
            clearScreenshots: { [pointingScreenshots] in pointingScreenshots.clear() }, archiver: memoryArchiver,
            power: PowerAssertionKeeper(asserting: IOKitPowerAssertion()),
            // 待办交接(ADR-0056 第 10 条):看板的卡完成 / 失败 / 停止 → 待办自动勾掉或标「没办成」,对话里说一声
            todoHandoff: todoHandoff))
        self.agents = agents
        let routeSettings = RouteSettingsModel(loader: routeLoader, triggers: triggers)
        self.routeSettings = routeSettings
        triggers.onRoutes = { [weak agents, weak routeSettings] load in
            Task { @MainActor in
                agents?.routesChanged(load.table)
                await routeSettings?.refresh()
            }
        }
        // MCP 出了问题让该知道的 agent 知道(ADR-0018,2026-12-21):挂了这个 server 的、正在跑的,往插队格捎一句事实;
        // 派出去的活,任务结果带上这段时间的问题
        mcp.onAgentProblem = { [weak agents] problem in
            Task { @MainActor in agents?.noteMCPProblem(problem) }
        }
        // 收音期间的指点(ADR-0019 P2):工具栏浮在状态浮窗旁(浮窗的玻璃卡摆定了就通知它挪),覆盖窗收手势,
        // 工具键按住装填。每一场收音领一个新批号,这一批的指点钉住的元素:话交出去了按归属归 PointingPins 管,
        // 没交出去由控制器按批当场放掉。对话窗口那路的批也浮工具栏(ADR-0049 真机反馈),
        // 两个位置源各报各的,工具栏跟「装填态归哪一批」的那一方
        let pointingKeys = PointingKeySource()
        pointingKeys.install()
        let pointingSurface = PointingSurface(keyLabels: { pointingKeys.keyLabels })
        // 选择器的悬停读链(ADR-0050):悬停高亮与滚轮换层级画在覆盖窗上,链去 AXSnapshotter 现读
        pointingSurface.hoverProbe = { [snapshotter] point in snapshotter.probeChain(at: point) }
        self.pointingSurface = pointingSurface
        livePanel?.onWritingChanged = { $0 ? SessionEscape.beginYield() : SessionEscape.endYield() }
        livePanel?.onCardLayout = { [pointingSurface] card, visible in
            pointingSurface.layout(beside: card, in: visible, from: .statusPanel)
        }
        let pointing = PointingController(
            surface: pointingSurface, keys: pointingKeys,
            resolver: .live(snapshotter: snapshotter,
                            drop: { snapshotter.releasePointing($0) }, // 没交出去的批:按归属当场放,代号作废
                            // 截图与圈选的取图(ADR-0019 P3、ADR-0049 第三轮真机反馈):look 同一条截图路,
                            // 从整幅里裁出范围;长边压到 1600 像素以内再交出去(两条取图路都过压缩)
                            captureRegion: { [screenCapturer] rect in
                                guard let jpeg = await screenCapturer.screenshot(in: rect) else { return nil }
                                return PointingImage.compressedJPEG(jpeg)
                            }),
            screenshots: pointingScreenshots)
        self.pointing = pointing
        let capture = UtteranceCapture(
            transcriber: transcriber, status: captureStatus, sound: sound, sessions: sessions,
            selectedText: { snapshotter.focusedSelectedText() }, // 选区随这句话带走,改写类的活要用
            nextOwner: { [agents] in agents.pins.nextOwner() }, // 每场收音领一个新批号:钉住的元素按批记归属
            pointing: pointing,
            onUtterance: { [agents] captured in agents.utterance(captured) })
        self.capture = capture
        let coordinator = SessionCoordinator(dictation: dictationMode, agent: capture)
        self.coordinator = coordinator
        // 停止(Esc / /stop / 手机上的 Stop 同一路):先建,手机的停止闭包接它
        let commands = AgentCommands(
            coordinator: coordinator, main: main, status: statusArbiter.presenter(for: .mainAgent),
            setEscape: { SessionEscape.setActive($0) })
        self.commands = commands
        // 运行中重新加载(/reload,ADR-0031):MCP 重连、skill 重扫、干活 Agent 换 profile 与路由、主 Agent 换配置(下一轮生效)
        // 建在手机遥控的接线之前:手机来的 /reload 也走它
        let configReloader = ConfigReloader.live(mcp: mcp, hooks: hooks, makeWorker: makeWorker, agents: agents,
                                                 mainLocal: mainCatalog, triggers: triggers, routes: routeLoader, plugins: plugins,
                                                 models: models.runtime, feed: chatFeed)
        self.configReloader = configReloader
        // 插件设置里改了「给谁用」:走同一套重新加载
        Task { [plugins] in await plugins.whenAgentsChange { _ = await configReloader.reload() } }
        // 手机遥控(ADR-0036):令牌落在这里,第一次打开「手机」页的开关才生成;上次退出时开着,启动就把监听打开。
        // 对话与附件两个服务经 extraServices 注册:发话走打字入口(带 via,ADR-0036 第 3.4 节),停止走上面那条 Esc 路
        let phoneConversation = PhoneConversationSource.wired(
            feed: chatFeed, clocks: turnClocks, permissions: permissionState,
            mainEffort: { [runtime = models.runtime] in runtime.mainChoice.effort },
            imageURL: { [sessions] name, session in sessions.imageURL(name: name, session: session) },
            send: { [weak agents, pathAltered] text, attachments in
                agents?.entries.sendTyped(text, via: InputEntries.phoneVia, attachments: attachments, altered: pathAltered)
            },
            stop: { [commands] in commands.interruptAll() })
        // 命令服务(ADR-0036 第 4 节):新开、切回、压缩走主 Agent 的运行器,成败经状态码回手机;
        // 重读的摘要照 Mac 一样作提示行进消息列表;权限档与思考强度全机一份
        let phoneCommands = PhoneCommandSource.wired(
            main: main, permissions: permissionState,
            reload: { [configReloader, chatFeed] in
                let summary = await configReloader.reload()
                chatFeed.addNotice(summary)
                return summary
            })
        // 任务服务(第 3.3 节):卡经账本下发;停止与一步全文走任务卡上那几个入口,不另写一份
        let taskActions = agents.taskActions
        let phoneTasks = PhoneTaskSource.wired(
            ledger: agents.board,
            // 干活 Agent 还没接上时如实回没停成(契约:返回 = 已发出)
            stop: { [weak agents] taskID in
                guard let agents, agents.pool != nil else { return false }
                taskActions.stop?(taskID)
                return true
            },
            stepDetail: { await taskActions.stepDetail($0, $1)?.detail }, stepUsage: taskActions.stepUsage, backfill: agents.backfill)
        // 推送(ADR-0061):定时开的那一串事情做完了,经推送流给各台手机。链上还有没有在跑的任务按根查事件日志、再问看板
        let schedulePush = SchedulePushCoordinator(
            main: main, feed: chatFeed,
            eventsUnderRoot: { [eventHub] root in (try? await eventHub.store?.events(rootSeq: root).events) ?? [] },
            unfinished: { [taskBoard] taskID in taskBoard.card(taskID: taskID).map { !$0.column.isFinished } ?? false },
            push: { [phonePush] in phonePush.source.post($0) })
        self.schedulePush = schedulePush
        // 服务实例全机一份,每次起服务端时算一遍清单:每个监听地址各起一个服务端,注册的是同一份
        let conversationServices = phoneConversation.services
        let commandServices = phoneCommands.services
        let taskServices = phoneTasks.services
        let approvalServices = phoneApprovals.services
        let questionServices = phoneQuestions.services
        let pushServices = phonePush.services
        let remote = RemoteBridge(
            version: .runningApp,
            tokens: KeychainTokenStore(keychain: pairingKeychain, legacyFile: VelaHome.url("remote-token")),
            deviceName: Host.current().localizedName ?? "Mac",
            extraServices: {
                conversationServices() + commandServices() + taskServices() + approvalServices() + questionServices() + pushServices()
            })
        self.remote = remote
        self.phoneConversation = phoneConversation.source
        self.phoneCommands = phoneCommands.source
        phoneSettings = PhoneSettingsModel(remote: remote, makeCodeImage: { PairingCodeImage.makeForScreen($0) })
        triggers.report(startupLoad)
        // 「Agent 配置」页(ADR-0038):重新加载走 /reload 同一条路
        let phoneCommandSource = phoneCommands.source
        agentConfigSettings = AgentConfigSettingsModel.live(mcp: mcp, hooks: hooks) { [configReloader, phoneCommandSource] in
            let summary = await configReloader.reload()
            phoneCommandSource.forgetSkills()
            return summary
        }
        // agents 目录改了自动重新加载(接好 MCP 不用再打 /reload);摘要照手机的重读一样进消息列表
        configReloader.startWatching(from: agentStore) { [chatFeed, phoneCommandSource] summary in
            phoneCommandSource.forgetSkills()
            chatFeed.addNotice(summary)
        }
        Task { @MainActor [agents, taskBoardStartup, hooks, plugins, eventHub, dreamer] in
            await triggers.startWatching()
            // hooks.json 的自动重读(ADR-0028 第 14 节):文件被外部改了不用再手动 /reload
            hooks.startWatching()
            await agents.start(after: taskBoardStartup)
            triggers.start()
            // 定时节点在定时源开起来之后接(ADR-0046):上次进程收下没处理的请求,接上后接着处理
            let boundary = await eventHub.store?.startupBoundary ?? 0
            await eventHub.connect(ScheduleRequestNode(startupBoundary: boundary) { await triggers.perform($0, redelivered: $1) })
            await eventHub.connect(DreamNode { await dreamer.run() })
            // 插件报来的事要等两类 Agent 接上了才收(设计 c.5)
            await plugins.start()
        }
        // Esc / 点按热键 = 停:收音中的会话关麦作废,主 Agent 停当前这一轮、清空两格;在跑的任务不受影响(4.4 第 7 条)
        // 只有全局 Esc 走 `escapePressed`:指点胶囊开着那一按已被接管(关胶囊回到对话窗口,不打断),
        // 装填着指点工具先卸下装填、不打断这一句(ADR-0019「Esc → 卸下」),都没占才是停;
        // 停止钮、手机 Stop、Agent 键点按照常 `interruptAll`(点按 = 停,不劫持成关胶囊)
        SessionEscape.install { [weak commands, weak pointing] in
            commands?.escapePressed(unloadArmed: { pointing?.unloadIfLoaded() ?? false })
        }
        // Esc 只在有收音会话、或主 Agent 这一轮在回应用户的话、或手动压缩在进行时占着(转述任务结果等不占)
        coordinator.onActivityChanged = { [weak commands] _ in commands?.refreshEscape() }
        main.onAnsweringPersonChanged = { [weak commands] _ in commands?.refreshEscape() }
        // 主 Agent 忙闲的接线(放指点、防睡保跑)在 AgentAssembly 里;AppEnvironment 不另挂一遍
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
        coordinator.onMissedUtterance = { [captureStatus, sound] in
            captureStatus.show(.error("上一个任务刚在收尾,这句没录到,请再说一次"))
            sound.playError()
        }
        self.sound = sound
        self.stats = stats
        self.shortcuts = shortcuts

        // 人没在看对话窗口时:在跑的出对话小卡,收尾弹系统通知、小卡上留标记;上次退出时没做完的那一轮也一样
        let isChatInFront: @MainActor () -> Bool = { [weak self] in self?.chatWindow.isInFront == true }
        commands.isChatInFront = isChatInFront
        let runNotice = RunNotice(center: SystemReminderCenter(), isChatInFront: isChatInFront) { [statusArbiter] text, failed in
            if failed { statusArbiter.notice(text) } else { statusArbiter.inform(text) }
        }
        main.isChatInFront = isChatInFront
        main.onTypedTurnChanged = { [weak self] in self?.chatMini.refresh() }
        main.onTurnEnded { [weak self] in
            runNotice.turnEnded($0)
            Task { await planQuota.refresh() }
            self?.chatMini.turnEnded($0)
        }
        main.onTurnCutShort = { [weak self] in
            runNotice.cutShort($0)
            self?.chatMini.cutShort($0)
        }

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
        planQuota.start()
        Task { [permissions] in await permissions.refresh() }
        refreshHotkeyLabels()
        // 对话窗口热键:按下即开 / 关(不走按住判定;ADR-0021)
        ChatWindowHotkey.onToggle { [weak self] in self?.chatWindow.toggle() }
        // 待办面板热键:同样按下即开关(ADR-0056 第 3 条;2026-12-31 起默认 ⌃⌥T,撞了用户录过的键会让路)
        TodoPanelHotkey.onToggle { [weak self] in self?.todoPanel.settings.toggleOpen() }
    }

    /// 决策模型的客户端配置:名称与单次输出上限跟着所选模型走,思考强度、思考回传、保留式思考从偏好读(工单 10,ADR-0026 第 3、5 节)。
    /// 思考强度与思考回传每次请求现读。单独成一个函数,测试从这里核对接线
    nonisolated static func brainConfig(apiKey: String, endpoint: ModelEndpoint = .default,
                                        model: String = ModelPreferences.defaultBrain,
                                        maxOutputTokens: Int = ModelPreferences.defaultMaxOutputTokens) -> OpenAICompatibleClient.Config {
        var config = OpenAICompatibleClient.Config(apiKey: apiKey, baseURL: endpoint.requestURL)
        config.model = model
        config.reasoningEffortSource = { ModelPreferences.reasoningEffort }
        config.maxTokens = maxOutputTokens
        config.clearThinking = ModelPreferences.preservesThinking
        config.carryReasoningSource = { ModelPreferences.carriesReasoning }
        return config
    }

    // MARK: - 对话窗口

    /// 对话窗口发来的文字(见 `InputEntries.sendTyped`);带指向时正文写「用户指了」(ADR-0049)
    func sendTyped(_ text: String, attachments: [InputAttachment] = [], pointed: DraftPointingBatch? = nil) {
        var said: String?
        if let pointed, !pointed.inputs.isEmpty {
            said = Self.sendPointing(pointed, transcript: text, pins: agents.pins, pointing: pointing)
        }
        agents.entries.sendTyped(text, attachments: attachments, said: said, altered: pathAltered)
    }

    /// 打字那路带指向的交出次序(ADR-0049):先钉住这一批(记下所指的应用,ADR-0051),再**同步**交出——
    /// `settle` 是 async 而发送链是同步的,「hold → 交出 → 事件进 hub」不能靠 Task 的调度顺序;
    /// 图随消息当附件(ADR-0049 第三轮):全存成了附件就不进单格槽;有图没存成附件的(存盘失败、
    /// 或发送时后台存盘还没落定)把最后一张退回单格槽,正文那句「随下一次屏幕观察给出」才不失实。
    /// 单独成一个函数:调用序有测试盯着
    @MainActor static func sendPointing(_ pointed: DraftPointingBatch, transcript: String,
                                        pins: PointingPins, pointing: PointingController) -> String {
        pins.hold(owner: pointed.owner, pointedCount: pointed.inputs.count,
                  refs: pointed.inputs.compactMap { $0.target?.ref })
        pointing.settleNow(owner: pointed.owner, handedOver: true) // 交出收尾:钉移交、批账摘走
        var fallbackJPEG: Data?
        for (index, input) in pointed.inputs.enumerated() where input.imageJPEG != nil {
            let name = pointed.imageNames.indices.contains(index) ? pointed.imageNames[index] : ""
            if name.isEmpty { fallbackJPEG = input.imageJPEG } // 没存成附件的最后一张(settleNow 的返回值不分存没存成,这里自己算)
        }
        if let fallbackJPEG { pointing.publishScreenshot(fallbackJPEG) }
        return PointingMessage.render(transcript: transcript, pointed: pointed.inputs, imageNames: pointed.imageNames)
    }

    /// Esc / 点按热键(ADR-0024 4.4 第 6、7 条):收音中的会话作废,主 Agent 停当前这一轮;不碰任务
    func interruptAll() {
        commands.interruptAll()
    }

    /// 菜单「重新开始对话」(ADR-0024 4.3 第 7 条);对话窗口的 /new 经 ComposerCommandActions 汇到同一路。
    /// 草稿批跟着作废:放钉、清块、号置空(ADR-0049)
    func startOverAgent() {
        Task { @MainActor [commands, chatWindow] in
            await chatWindow.discardDraftPointing()
            await commands.startOver()
        }
    }

    /// 「用量」页与对话窗口顶栏:从会话记录重算每日账,交回算完的
    func recountUsage() async -> [UsageRow] {
        await usageDays.recount(from: sessions)
        return await usageDays.rows()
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
        PointingToolKeys.refreshDefaults() // Agent 键改了:没手动录过的指点工具键跟着换默认组合
    }

    /// 设置里调确认阈值:保存并即时生效。
    func setHoldThreshold(ms: Int) {
        hotkeyPrefs.setHoldThresholdMs(ms)
        holdThresholdMs = hotkeyPrefs.holdThresholdMs
        hotkeys.reconfigure(hotkeyPrefs.engineConfig())
    }
}

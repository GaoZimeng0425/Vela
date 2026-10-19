import SwiftUI
import HotkeyCenter
import AudioIn
import Transcriber
import TextInjector
import StatusSurface
import Permissions
import Session
import Speaker
import UsageStats
import ShortcutsBridge
import Brain
import Tools
import ScreenContext
import AgentCore

/// 依赖容器:全仓唯一允许引用具体实现做组装的地方(ADR-0001)。
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    /// 状态浮窗经 menuTitle 闭包回写的菜单文案
    @Published var menuTitle: String = "Vela 就绪"
    /// 启动期非致命错误(如热键 tap 装不上),菜单可见
    @Published var startupError: String?
    /// 最新权限快照(巡检 + 授权后广播;菜单逐项渲染)
    @Published var permissionReports: [PermissionReport] = []
    /// 快捷指令桥(菜单触发;M2 后同时作为 run_shortcut 工具底座)
    @Published var shortcutNames: [String] = []
    @Published var shortcutResult: String?

    let hotkeys: any HotkeySourcing
    let audio: any AudioSourcing
    let transcriber: any Transcribing
    let injector: any TextInjecting
    let status: any StatusPresenting
    let permissions: PermissionCenter
    /// 启动时热键监听没装上(多半是缺「设备控制」);补开权限后要重启才生效
    let hotkeysFailedAtLaunch: Bool
    /// 会话协调器:热键 → 会话(同一时刻只有一个;新按下 = 打断旧的)
    let coordinator: SessionCoordinator
    let agent: AgentFlow
    let sound: any FeedbackSounding
    let stats: any UsageStatsRecording
    let shortcuts: any ShortcutsRunning

    init(
        hotkeys: (any HotkeySourcing)? = nil,
        audio: any AudioSourcing = AudioEngineSource(),
        transcriber: any Transcribing = HybridTranscriber(
            engine: SpeechAnalyzerEngine(input: .microphone, locale: Locale(identifier: "zh-CN")),
            finalizer: StubWhisperFinalizer()   // whisper.cpp 依赖接入前为降级终稿
        ),
        injector: any TextInjecting = TextInjector(),
        status: (any StatusPresenting)? = nil,
        permissions: PermissionCenter = PermissionCenter(),
        dictation: (any SessionMode)? = nil,
        sound: any FeedbackSounding = NSSoundFeedback(),
        stats: any UsageStatsRecording = JSONUsageStatsStore(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner()
    ) {
        // 热键 tap 装配失败(无 AX 权限等)不致命:降级 Noop 并记录给菜单
        let realHotkeys: any HotkeySourcing
        if let hotkeys {
            realHotkeys = hotkeys
            hotkeysFailedAtLaunch = false
        } else if let source = try? EventTapHotkeySource(config: Self.hotkeyConfig()) {
            realHotkeys = source
            hotkeysFailedAtLaunch = false
        } else {
            realHotkeys = NoopHotkeySource()
            hotkeysFailedAtLaunch = true
            startupError = "热键监听启动失败:请检查「设备控制和数据访问」权限后重启"
            FileHandle.standardError.write(
                "[vela-debug] EventTapHotkeySource 装配失败,已降级 Noop\n".data(using: .utf8)!)
        }
        self.hotkeys = realHotkeys

        self.audio = audio
        self.transcriber = transcriber
        self.injector = injector

        let presenter: any StatusPresenting
        if let status {
            presenter = status
        } else {
            // 闭包体内取 shared(调用期求值,init 已完成;不得在捕获列表里求值,会递归)
            presenter = StatusPanelController(menuTitle: { title in
                AppEnvironment.shared.menuTitle = title
            })
        }
        self.status = presenter
        self.permissions = permissions
        // 屏幕上下文:AX 快照器由传感器(采快照、刷新 ref 表)与工具(按 ref 操作)共享同一实例
        let screenCapturer = ScreenCaptureKitCapturer()
        let snapshotter = AXSnapshotter()
        // 模型(ADR-0011 方案 B):决策 = 文本模型看 AX 观察;视觉 = look 工具按需看截图。
        // 无 key 时装「一用就报错」的占位,面板给出配置指引,而不是静默不可用
        let brainModel: any LanguageModel
        let visionModel: any LanguageModel
        if let key = APIKeys.resolveZAI() {
            var brainConfig = OpenAICompatibleClient.Config(apiKey: key)
            brainConfig.reasoningEffort = "low"  // glm-5.x 不能关思考,只能调低;单步 GUI 决策够用(ADR-0011)
            brainModel = OpenAICompatibleClient(config: brainConfig)
            var visionConfig = OpenAICompatibleClient.Config(apiKey: key)
            visionConfig.model = "glm-5.3-flash"
            visionConfig.visionModel = nil
            visionModel = OpenAICompatibleClient(config: visionConfig)
        } else {
            brainModel = UnconfiguredModel()
            visionModel = UnconfiguredModel()
        }
        // 工具注册表(六个动作工具 + look);打字走 TextInjector 三级回落
        let toolRegistry = ToolRegistry(
            typing: TextInjectorTyping(injector: injector), elements: snapshotter, shortcuts: shortcuts,
            vision: visionModel, screenshot: { await screenCapturer.screenshot() })
        let dictationMode = dictation ?? DictationFlow(
            transcriber: transcriber, injector: injector, status: presenter,
            sound: sound, stats: stats
        )
        self.agent = AgentFlow(
            transcriber: transcriber, model: brainModel, tools: toolRegistry,
            sensors: ScreenSensor(snapshot: { snapshotter.capture() }),  // 文本优先:观察不带图
            status: presenter, sound: sound,
            tts: AVSpeechSynthesizerAdapter(),
            gate: RuleTableGateKeeper(),
            frontmostBundleID: { await MainActor.run { NSWorkspace.shared.frontmostApplication?.bundleIdentifier } },
            selectedText: { AXSnapshotter.focusedSelectedText() }  // ⌃⌥ + 有选区 → Edit 快路径
        )
        self.coordinator = SessionCoordinator(dictation: dictationMode, agent: agent)
        coordinator.onMissedUtterance = { [presenter, sound] in
            presenter.show(.error("上一个任务刚在收尾,这句没录到,请再说一次"))
            sound.playError()
        }
        self.sound = sound
        self.stats = stats
        self.shortcuts = shortcuts

        // 麦克风授权预请求:启动即弹 TCC 询问,别等到第一次按住 fn 才发现没权限
        Task { _ = await SpeechAnalyzerEngine.ensureMicPermission() }

        // 权限:订阅状态流 + 5s 巡检——用户在系统设置里开启后,菜单无需重启自动变绿
        Task { [weak self, permissions] in
            for await reports in permissions.updates() {
                self?.permissionReports = reports
            }
        }
        permissions.startPatrol(every: .seconds(5))
        Task { [permissions] in await permissions.refresh() }
    }

    /// 启动时热键没装上、而现在「设备控制」已授权 → 需要重启 Vela 才能启用热键。
    var needsRestartForHotkeys: Bool {
        hotkeysFailedAtLaunch
            && permissionReports.contains { $0.item == .deviceControl && $0.state == .ok }
    }

    /// 重启自己(新开一个实例后退出当前实例)。
    func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    /// 确认式按下阈值的用户默认值键(毫秒;缺省 150,0 = 按下立即确认)。
    static let hotkeyHoldThresholdKey = "vela.hotkeyHoldThresholdMs"

    private static func hotkeyConfig() -> HotkeyEngine.Config {
        var config = HotkeyEngine.Config()
        if let ms = UserDefaults.standard.object(forKey: hotkeyHoldThresholdKey) as? Int, ms >= 0 {
            config.holdThresholdMs = UInt64(ms)
        }
        return config
    }

    // MARK: - 快捷指令

    func refreshShortcuts() async {
        do {
            shortcutNames = try await shortcuts.listNames()
        } catch {
            shortcutNames = []
            shortcutResult = "⚠️ \(describe(error))"
        }
    }

    func runShortcut(_ name: String) async {
        shortcutResult = "⏳ 正在运行「\(name)」…"
        do {
            let started = Date()
            let output = try await shortcuts.run(name: name, input: nil)
            let seconds = Int(Date().timeIntervalSince(started))
            shortcutResult = output.isEmpty
                ? "✓ 「\(name)」(\(seconds)s)"
                : "✓ 「\(name)」(\(seconds)s):\(output.prefix(60))"
        } catch {
            shortcutResult = "⚠️ \(describe(error))"
        }
    }

    private func describe(_ error: Error) -> String {
        (error as? ShortcutsError)?.description ?? error.localizedDescription
    }
}

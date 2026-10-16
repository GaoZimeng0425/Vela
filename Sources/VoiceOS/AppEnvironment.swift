import SwiftUI
import HotkeyCenter
import AudioIn
import Transcriber
import TextInjector
import StatusSurface
import Permissions
import Session

/// 依赖容器:全仓唯一允许引用具体实现做组装的地方(ADR-0001)。
/// I7 起挂真实现;preview/测试仍可整体替换为假件。
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    /// 状态浮窗经 menuTitle 闭包回写的菜单文案(I6 的 SessionPhase.menuTitle 映射)
    @Published var menuTitle: String = "VoiceOS 就绪"
    /// 启动期非致命错误(如热键 tap 装不上),菜单可见
    @Published var startupError: String?

    let hotkeys: any HotkeySourcing
    let audio: any AudioSourcing
    let transcriber: any Transcribing
    let injector: any TextInjecting
    let status: any StatusPresenting
    let permissions: any PermissionSourcing
    let session: any SessionControlling

    init(
        hotkeys: (any HotkeySourcing)? = nil,
        audio: any AudioSourcing = AudioEngineSource(),
        transcriber: any Transcribing = HybridTranscriber(
            engine: SpeechAnalyzerEngine(input: .microphone, locale: Locale(identifier: "zh-CN")),
            finalizer: StubWhisperFinalizer()   // whisper.cpp 依赖接入前为降级终稿(见 ADR-0005/工单 I4)
        ),
        injector: any TextInjecting = TextInjector(),
        status: (any StatusPresenting)? = nil,
        permissions: any PermissionSourcing = PermissionCenter(),
        session: (any SessionControlling)? = nil
    ) {
        // 热键 tap 装配失败(无 AX 权限等)不致命:降级 Noop 并记录给菜单
        let realHotkeys: any HotkeySourcing
        if let hotkeys {
            realHotkeys = hotkeys
        } else if let source = try? EventTapHotkeySource() {
            realHotkeys = source
        } else {
            realHotkeys = NoopHotkeySource()
            startupError = "热键监听启动失败:请检查「设备控制和数据访问」权限后重启"
        }
        self.hotkeys = realHotkeys

        // M1 注:实时段引擎自持麦克风采集(SpeechAnalyzerEngine 注释),
        // AudioIn 统一供流留 M2;audio 先挂真源供 selftest/后续使用。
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
        self.session = session ?? DictationFlow(
            transcriber: transcriber, injector: injector, status: presenter
        )
    }
}

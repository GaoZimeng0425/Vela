import SwiftUI
import HotkeyCenter
import AudioIn
import Transcriber
import TextInjector
import StatusSurface
import Permissions
import Session

/// 依赖容器:全仓唯一允许引用具体实现做组装的地方(ADR-0001)。
/// M1 骨架全部挂 Noop 占位,I7 换成真实现;preview/测试可整体替换。
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    let hotkeys: any HotkeySourcing
    let audio: any AudioSourcing
    let transcriber: any Transcribing
    let injector: any TextInjecting
    let status: any StatusPresenting
    let permissions: any PermissionSourcing
    let session: any SessionControlling

    init(
        hotkeys: any HotkeySourcing = NoopHotkeySource(),
        audio: any AudioSourcing = NoopAudioSource(),
        transcriber: any Transcribing = NoopTranscriber(),
        injector: any TextInjecting = NoopInjector(),
        status: any StatusPresenting = NoopStatusPresenter(),
        permissions: any PermissionSourcing = NoopPermissions(),
        session: any SessionControlling = NoopSession()
    ) {
        self.hotkeys = hotkeys
        self.audio = audio
        self.transcriber = transcriber
        self.injector = injector
        self.status = status
        self.permissions = permissions
        self.session = session
    }
}

import SwiftUI
import HotkeyCenter
import Permissions
import Transcriber

@main
struct VoiceOSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 必须在 SwiftUI 场景装配前切 accessory,否则 MenuBarExtra 状态项不创建
        // (实测:didFinishLaunching 里切会导致零窗口、菜单栏无图标)。
        // 此刻 NSApp 全局仍为 nil,用 .shared 按需创建(隐式解包 NSApp 会崩)
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra("VoiceOS", systemImage: "waveform.circle.fill") {
            AppMenu()
                .environmentObject(AppEnvironment.shared)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// app 级生命周期:热键→会话路由、--selftest 入口
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotkeyTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") {
            runSelftest()
            return
        }
        routeHotkeys()
    }

    /// 热键事件 → 会话(M1:听写配对;toggleHandsFree 留 M2 Agent 模式)
    @MainActor
    private func routeHotkeys() {
        let env = AppEnvironment.shared
        hotkeyTask = Task { [weak env] in
            for await event in env?.hotkeys.events ?? AsyncStream.finished() {
                guard let env else { break }
                switch event.kind {
                case .dictateDown: await env.session.startDictation()
                case .dictateUp: await env.session.finishDictation()
                case .agentDown, .agentUp, .toggleHandsFree: break  // M2
                }
            }
        }
    }

    /// `--selftest m1`:不进 UI 的模块自检汇总,跑完退出
    @MainActor
    private func runSelftest() {
        Task {
            let env = AppEnvironment.shared
            print("== VoiceOS M1 selftest ==")

            // 权限快照
            let reports = await env.permissions.snapshot()
            for r in reports { print("perm \(r.item.rawValue): \(String(describing: r.state))") }

            // 转写管道自检(合成 PCM,不占麦克风;需语音识别权限)
            await ASRSelftest.run()

            // 注入:干跑捕获(不注入文字,仅报告目标判定)
            env.injector.captureTarget()

            if let err = env.startupError { print("startupError: \(err)") }
            print("== selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}

extension AsyncStream {
    /// 空流便捷(热键缺位时路由自然结束)
    static func finished() -> AsyncStream<Element> { AsyncStream { $0.finish() } }
}

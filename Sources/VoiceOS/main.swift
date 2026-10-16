import SwiftUI

@main
struct VoiceOSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("VoiceOS", systemImage: "waveform.circle.fill") {
            AppMenu()
                .environmentObject(AppEnvironment.shared)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// app 级生命周期;菜单栏常驻(accessory 策略,无 Dock 图标)
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

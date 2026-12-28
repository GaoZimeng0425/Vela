import AppKit
import Foundation
import SwiftUI
import Testing
import WebAccess
@testable import Vela

private struct Failing: WebTransport {
    func send(_ request: URLRequest) async throws -> WebResponse {
        throw WebTransportError.unreachable("Could not connect to the server.")
    }
}

/// 「联网」页与弹窗离屏出图(给了 VELA_WEB_SHOTS 存图的目录才跑),深浅色各一套
@MainActor
@Suite("联网页离屏出图", .enabled(if: ProcessInfo.processInfo.environment["VELA_WEB_SHOTS"] != nil),
       .serialized, .timeLimit(.minutes(2)))
struct WebSettingsSnapshotTests {
    @Test(arguments: [false, true])
    func shoot(dark: Bool) async throws {
        _ = NSApplication.shared
        let name = "vela.test.web.shots.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = WebAssembly(defaults: defaults, keychain: MemoryKeychain(), transport: Failing(), watch: { _ in }).settings()
        try await picture(WebSettingsPage(model: model), "page", 620, 820, dark: dark)
        let rustxng = try #require(WebService.named("rustxng"))
        let exa = try #require(WebService.named("exa"))
        model.setSearch("exa")
        model.setFetch(WebConfig.off)
        try model.save(try #require(WebService.named("tavily")), key: "shot-key", address: "")
        await model.test(rustxng)
        try await picture(WebSettingsPage(model: model), "missing-and-failed", 620, 900, dark: dark)
        try await picture(WebServiceEditor(settings: model, service: exa), "editor-key", 480, 320, dark: dark)
        try await picture(WebServiceEditor(settings: model, service: rustxng), "editor-address", 480, 320, dark: dark)
    }

    private func picture(_ view: some View, _ name: String, _ width: Double, _ height: Double, dark: Bool) async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["VELA_WEB_SHOTS"])
        let host = NSHostingView(rootView: view.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
    }
}

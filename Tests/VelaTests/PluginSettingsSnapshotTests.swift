import AppKit
import Session
import SwiftUI
import Testing
@testable import Vela

/// 「插件」页与弹窗离屏出图(给了 VELA_PLUGIN_SHOTS 存图的目录才跑),深浅色各一套
@MainActor
@Suite("插件页离屏出图", .enabled(if: ProcessInfo.processInfo.environment["VELA_PLUGIN_SHOTS"] != nil),
       .serialized, .timeLimit(.minutes(2)))
struct PluginSettingsSnapshotTests {
    private let agents = [PluginAgentChoice(id: "main"), PluginAgentChoice(id: "desktop")]

    @Test(arguments: [false, true])
    func shoot(dark: Bool) async throws {
        _ = NSApplication.shared
        for (name, repositories, width, height) in [("empty", [], 620.0, 300.0), ("list", SamplePlugins.all, 620, 1200),
                                                    ("narrow", SamplePlugins.all, 420, 1350)] {
            let model = PluginSettingsModel(plugins: SamplePlugins(repositories: repositories))
            await model.refresh()
            try await picture(PluginsSettingsForm(model: model, agents: agents), name, width, height, dark: dark)
        }
        for (name, plugin) in [("first", SamplePlugins.slack(review: .firstOpen)), ("usual", SamplePlugins.slack())] {
            let model = PluginSettingsModel(plugins: SamplePlugins())
            await model.refresh()
            try await picture(PluginDialog(model: model, plugin: plugin, agents: agents), name, 540, 1000, dark: dark)
        }
        let large = PluginSettingsModel(plugins: SamplePlugins(repositories: [SamplePlugins.large]))
        await large.refresh()
        try await picture(PluginsSettingsForm(model: large, agents: agents), "large-window", 620, 700, dark: dark)
        try await picture(PluginsSettingsForm(model: large, agents: agents), "large-full", 620, 2400, dark: dark)
        // 整个仓库都用不了:只剩收起来的那一行
        let none = PluginSettingsModel(plugins: SamplePlugins(repositories: [PluginRepositoryInfo(
            id: .github("example/tools"), title: "example/tools", commit: "0f1e2d3c4b5a",
            plugins: SamplePlugins.large.plugins.filter(\.isSetAside))]))
        await none.refresh()
        try await picture(PluginsSettingsForm(model: none, agents: agents), "all-unusable", 620, 360, dark: dark)
        let added = Form {
            AddRepositorySections(address: .constant(""), isPulling: false, failure: nil,
                                  added: SamplePlugins.largeChange, submit: {})
        }.formStyle(.grouped)
        try await picture(added, "added-many", 480, 520, dark: dark)
        // 一个都没填的头一次打开:格子得看得出能填
        let blank = SamplePlugins.plugin("slack", "Slack", enabled: false, state: .off, review: .firstOpen,
                                         parameters: SamplePlugins.parameters)
        let fields = Form {
            PluginDialogSections(plugin: blank, agents: agents,
                                 draft: .constant(PluginDraft(blank, defaultAgent: "main")), log: [], restart: {})
        }.formStyle(.grouped)
        try await picture(fields, "first-blank", 540, 1100, dark: dark)
        try await picture(AddRepositoryDialog(model: PluginSettingsModel(plugins: SamplePlugins())), "add", 480, 320, dark: dark)
    }

    private func picture(_ view: some View, _ name: String, _ width: Double, _ height: Double, dark: Bool) async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["VELA_PLUGIN_SHOTS"])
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

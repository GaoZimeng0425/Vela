import EventCore
import Foundation
import Synchronization
import Testing
import TestTempRoot
@testable import Vela

/// 设计第 i 节那个插件(`Tests/Fixtures/Plugins/folder-watch`)原样跑:系统的 python3、沙箱、真端口
@Suite("插件端到端:folder-watch", .timeLimit(.minutes(1)))
struct PluginFolderWatchTests {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Plugins/folder-watch")

    private final class Delivered: Sendable {
        let events = Mutex<[SourceEvent]>([])
        var all: [SourceEvent] { events.withLock { $0 } }
    }

    /// 最多等 30 秒(watch.py 最短 5 秒看一次,机器忙时 python 起得慢)
    private func wait(for condition: () async -> Bool) async -> Bool {
        for _ in 0..<600 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test("放一个文件进去,主 Agent 那边收得到;插件记着已接入")
    func reportsNewFile() async throws {
        let base = TestTempRoot.url.appendingPathComponent("folder-watch-\(UUID().uuidString)")
        let watched = base.appendingPathComponent("watched")
        let folder = base.appendingPathComponent("plugins/folder-watch")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let state = #"{"version":1,"source":{"kind":"folder","path":"\#(Self.fixture.path)"},"enabled":true,"#
            + #""values":{"folder":"\#(watched.path)","interval":5}}"#
        try Data(state.utf8).write(to: folder.appendingPathComponent("state.json"))
        let delivered = Delivered()
        let mounting = PluginMounting(.init(
            root: base.appendingPathComponent("plugins"), home: base,
            environment: { ["HOME": base.path, "PATH": "/usr/bin:/bin"] },
            deliver: { event in
                delivered.events.withLock { $0.append(event) }
                return .duplicate
            },
            watch: { _ in }, unwatch: { _ in }, log: { _ in }, notice: { _ in }))
        defer {
            mounting.stopForExit()
            try? FileManager.default.removeItem(at: base)
        }
        _ = await mounting.reload()
        #expect(await wait { await mounting.state(of: "folder-watch") == .connected(services: 1) })
        // 头一次只记下已有的:等它记完再放新文件
        let seen = folder.appendingPathComponent("data/seen.json")
        #expect(await wait { FileManager.default.fileExists(atPath: seen.path) })
        try Data("x".utf8).write(to: watched.appendingPathComponent("新的.txt"))
        #expect(await wait { !delivered.all.isEmpty })
        #expect(delivered.all.first?.type == "plugin.folder-watch")
    }
}

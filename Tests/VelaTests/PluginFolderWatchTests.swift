import AgentCore
import Foundation
import Session
import Synchronization
import Testing
import TestTempRoot
@testable import EventCore
@testable import Vela

/// 设计第 i 节那个插件(`Tests/Fixtures/Plugins/folder-watch`)原样跑:系统的 python3、沙箱、真端口
@Suite("插件端到端:folder-watch", .timeLimit(.minutes(5)))
struct PluginFolderWatchTests {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Plugins/folder-watch")

    private final class Delivered: Sendable {
        let events = Mutex<[SourceEvent]>([])
        var all: [SourceEvent] { events.withLock { $0 } }
    }

    /// 最多等 60 秒(watch.py 最短 5 秒看一次,机器忙时 python 起得慢)
    private func wait(for condition: () async -> Bool) async -> Bool {
        for _ in 0..<1200 {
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
            watch: { _ in }, unwatch: { _ in }, secrets: ConfigSecrets(store: MemoryKeychain()),
            agents: PluginFixture.agents(in: base), log: { _ in }, notice: { _ in }))
        defer {
            mounting.stopForExit()
            try? FileManager.default.removeItem(at: base)
        }
        await mounting.start()
        #expect(await wait { await mounting.state(of: "folder-watch") == .connected(services: 1) })
        // 头一次只记下已有的:等它记完再放新文件
        let seen = folder.appendingPathComponent("data/seen.json")
        #expect(await wait { FileManager.default.fileExists(atPath: seen.path) })
        try Data("x".utf8).write(to: watched.appendingPathComponent("新的.txt"))
        #expect(await wait { !delivered.all.isEmpty })
        #expect(delivered.all.first?.type == "plugin.folder-watch")
    }

    @Test("交动作:文件真的改了名、结果回来;问目录:内容送回")
    func runsActions() async throws {
        let base = TestTempRoot.url.appendingPathComponent("folder-watch-\(UUID().uuidString)")
        let watched = base.appendingPathComponent("watched")
        let folder = base.appendingPathComponent("plugins/folder-watch")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: watched.appendingPathComponent("旧名.txt"))
        let state = #"{"version":1,"source":{"kind":"folder","path":"\#(Self.fixture.path)"},"enabled":true,"#
            + #""values":{"folder":"\#(watched.path)","interval":5}}"#
        try Data(state.utf8).write(to: folder.appendingPathComponent("state.json"))
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let mounting = PluginMounting(.init(
            root: base.appendingPathComponent("plugins"), home: base,
            environment: { ["HOME": base.path, "PATH": "/usr/bin:/bin"] },
            deliver: { await hub.submit($0, from: PluginRoutes.nodeID) },
            watch: { _ in }, unwatch: { _ in }, secrets: ConfigSecrets(store: MemoryKeychain()),
            agents: PluginFixture.agents(in: base), log: { _ in }, notice: { _ in }))
        defer {
            mounting.stopForExit()
            try? FileManager.default.removeItem(at: base)
        }
        await mounting.connect(to: hub, boundary: 0)
        await mounting.start()
        #expect(await wait { await mounting.state(of: "folder-watch") == .connected(services: 1) })

        // 当作主 Agent 这一轮收下的那句话:工具用它的句柄发事件
        let typed = SourceEvent(id: "u1", type: "input.typed", summary: "改个名", body: .object(["text": .string("改个名")]))
        let said = try #require(await hub.submit(typed, from: "keyboard").recorded)
        let handle = EmitHandle(nodeID: "main", event: said, hub: hub)
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "测试", plugins: ["folder-watch"])
        let tools = mounting.tools(for: profile, local: CombinedTools([]), caller: .main, handle: { handle })

        let renamed = try await tools.execute(ToolCall(id: "1", name: EventTools.send,
                                                       args: eventArgs("folder-watch.rename_file",
                                                                       ["name": "旧名.txt", "new_name": "新名.txt"])))
        #expect(renamed.ok)
        #expect(await wait { (try? store.events(ofType: "outcome.completed.*").events.count) == 1 })
        #expect(FileManager.default.fileExists(atPath: watched.appendingPathComponent("新名.txt").path))
        #expect(!FileManager.default.fileExists(atPath: watched.appendingPathComponent("旧名.txt").path))
        let notes = await mounting.notes(for: .main)
        #expect(notes.first?.contains("已把 旧名.txt 改名为 新名.txt") == true)

        let listed = try await tools.execute(ToolCall(id: "2", name: EventTools.send, args: eventArgs("folder-watch.list_files")))
        #expect(listed.ok)
        #expect(await wait { (try? store.events(ofType: "outcome.answered.*").events.count) == 1 })
        let answer = try #require(try store.events(ofType: "outcome.answered.*").events.first)
        let content = MainAgentPort.fields(answer.body)["content"]
        #expect(content?.contains("一共 1 个文件") == true && content?.contains("新名.txt") == true)
    }
}

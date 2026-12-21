import Foundation
import MCPServer
import Testing
import TestWaits
@testable import Vela

/// hooks.json 的自动重读(ADR-0028 第 14 节):文件被外部改了(原地改写、写临时文件再改名覆盖、从无到有)就重读一遍,
/// 走与 /reload、设置页保存同一条 reload();去抖窗口里连写几次只重读一次;改坏了沿用上一份有效的规则并报出来。
/// 等待都带上限(TestWaits),不比墙钟:去抖的时长注入成测试好等的窗口
@Suite("钩子规则:自动重读", .timeLimit(.minutes(1)))
struct HookAutoReloadTests {
    /// 去抖窗口:三次本地写盘远落不进(写盘间隔毫秒级),测试等待的上限(5 秒)远盖过它
    private let debounce: Duration = .milliseconds(300)

    /// 一条规则一个文件版本,按 tool 名区分
    private static func rules(tool: String) -> String {
        #"{"hooks": {"tools/pre-execute": [{"server": "lab", "tool": "\#(tool)"}]}}"#
    }

    /// 报出来的提示
    final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func note(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    struct Kit {
        let mounting: HookMounting
        let url: URL
        let directory: URL
        let notes: Notes
    }

    /// initial:构造之前就放进目录的内容(HookMounting 启动时读一次的那份;不传就是文件不存在)
    private func make(initial: String? = nil) throws -> Kit {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vela-hook-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("hooks.json")
        if let initial { try write(initial, to: url) }
        let notes = Notes()
        let mounting = HookMounting(configURL: url, client: MCPClient(),
                                    mcpConfig: { MCPConfig(servers: []) }, announce: { notes.note($0) })
        return Kit(mounting: mounting, url: url, directory: directory, notes: notes)
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    /// 编辑器的写法:写临时文件,再改名盖到配置文件上(原地那次的 inode 就作废了)
    private func overwrite(_ text: String, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent("hooks-\(UUID().uuidString).tmp")
        try Data(text.utf8).write(to: temp)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }

    /// 现在生效的规则(挂上的钩子名)
    private func inEffect(_ kit: Kit) -> [String] {
        kit.mounting.load().config.rules.map(\.hookName)
    }

    private func clean(_ kit: Kit) {
        try? FileManager.default.removeItem(at: kit.directory)
    }

    @Test("原地改写后自动重读:现在生效的规则换成新的")
    func inPlaceRewrite() async throws {
        let kit = try make(initial: Self.rules(tool: "one"))
        defer { clean(kit) }
        #expect(kit.mounting.generation == 1)  // 启动时读过一次
        kit.mounting.startWatching(debounce: debounce)
        try write(Self.rules(tool: "two"), to: kit.url)
        // 版本 +1 是监视器重读的痕迹:测试自己没调过任何重读
        #expect(await TestWaits.until(within: .seconds(5)) { kit.mounting.generation == 2 })
        #expect(inEffect(kit) == ["MCP:lab/two"])
    }

    @Test("写临时文件再改名覆盖后也重读;文件原先不存在,建出来同样生效")
    func renameOverwrite() async throws {
        let kit = try make()
        defer { clean(kit) }
        kit.mounting.startWatching(debounce: debounce)
        try overwrite(Self.rules(tool: "one"), to: kit.url)
        #expect(await TestWaits.until(within: .seconds(5)) { kit.mounting.generation == 1 })
        #expect(inEffect(kit) == ["MCP:lab/one"])
        // 盯文件本身的监听会在改名覆盖后失效,盯目录的不会:换一次内容重读一次
        try overwrite(Self.rules(tool: "two"), to: kit.url)
        #expect(await TestWaits.until(within: .seconds(5)) { kit.mounting.generation == 2 })
        #expect(inEffect(kit) == ["MCP:lab/two"])
    }

    @Test("改坏了:沿用上一份有效的规则,问题报出来(同一批只报一次),版本不动")
    func brokenFileKeepsOldRules() async throws {
        let kit = try make(initial: Self.rules(tool: "one"))
        defer { clean(kit) }
        kit.mounting.startWatching(debounce: debounce)
        try write("{ oops", to: kit.url)
        #expect(await TestWaits.until(within: .seconds(5)) { !kit.notes.all.isEmpty })
        #expect(kit.notes.all.count == 1)
        #expect(kit.notes.all[0].contains("hooks.json 没有采用"))
        // 旧规则仍在:沿用上一份有效的;这一眼重读不再重复报
        let load = kit.mounting.load()
        #expect(load.origin == .previous)
        #expect(load.config.rules.map(\.hookName) == ["MCP:lab/one"])
        #expect(kit.notes.all.count == 1)
        // 版本没换:挂着的钩子不因此摘了重挂
        #expect(kit.mounting.generation == 1)
    }

    @Test("去抖:一个窗口里连写几次只重读一次,生效的是最后一次")
    func burstsCollapseToOneReload() async throws {
        let kit = try make(initial: Self.rules(tool: "one"))
        defer { clean(kit) }
        kit.mounting.startWatching(debounce: debounce)
        let before = kit.mounting.generation
        // 三次写盘落进同一个去抖窗口:只重读一次,版本恰好 +1
        try write(Self.rules(tool: "two"), to: kit.url)
        try write(Self.rules(tool: "three"), to: kit.url)
        try overwrite(Self.rules(tool: "four"), to: kit.url)
        #expect(await TestWaits.until(within: .seconds(5)) { kit.mounting.generation == before + 1 })
        #expect(inEffect(kit) == ["MCP:lab/four"])
        #expect(kit.mounting.generation == before + 1)
    }
}

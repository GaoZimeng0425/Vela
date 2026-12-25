import AgentCore
import EventCore
import Foundation
import Plugins
import Session
import Synchronization
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

private final class Collected<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

/// 临时目录里的插件根与本机文件夹插件;进程是真的 /bin/sh,入口是真的端口
private struct Fixture {
    let base: URL
    let root: URL
    let code: URL
    let delivered = Collected<SourceEvent>()
    let watched = Collected<String>()
    let unwatched = Collected<String>()
    let logs = Collected<String>()
    let notices = Collected<String>()
    let mounting: PluginMounting

    init(sandbox: (@Sendable (String) async -> Bool)? = nil,
         redact: @escaping @Sendable (String) -> String = { $0 }) throws {
        base = TestTempRoot.url.appendingPathComponent("plugin-mounting-\(UUID().uuidString)")
        root = base.appendingPathComponent("plugins")
        code = base.appendingPathComponent("code/folder-watch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (delivered, watched, unwatched, logs, notices) = (delivered, watched, unwatched, logs, notices)
        var parts = PluginMounting.Parts(
            root: root, home: base,
            environment: { ["HOME": "/nowhere", "PATH": "/usr/bin:/bin"] },
            deliver: { event in
                delivered.add(event)
                return .duplicate
            },
            watch: watched.add, unwatch: unwatched.add, log: logs.add, notice: notices.add)
        if let sandbox { parts.sandboxUsable = sandbox }
        parts.redact = redact
        mounting = PluginMounting(parts)
    }

    func install(_ name: String = "folder-watch", script: String, enabled: Bool = true, extra: String = "") throws {
        let manifest = code.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let json = #"{"name":"\#(name)","services":{"watch":{"command":"/bin/sh","args":["${CLAUDE_PLUGIN_ROOT}/run.sh"]\#(extra)}}}"#
        try Data(json.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: code.appendingPathComponent("run.sh"))
        try state(name, enabled: enabled)
    }

    func state(_ name: String = "folder-watch", enabled: Bool, path: URL? = nil) throws {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = #"{"version":1,"source":{"kind":"folder","path":"\#((path ?? code).path)"},"enabled":\#(enabled),"values":{}}"#
        try Data(record.utf8).write(to: folder.appendingPathComponent("state.json"))
    }

    /// 第二个插件:自己的代码目录,只带动作,进程什么也不做
    func installOther(_ name: String, actions: String) throws {
        let other = base.appendingPathComponent("code/\(name)")
        let manifest = other.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let json = #"{"name":"\#(name)","services":{"s":{"command":"/bin/cat","actions":[\#(actions)]}}}"#
        try Data(json.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try state(name, enabled: true, path: other)
    }

    func output(_ file: String, of name: String = "folder-watch") -> String? {
        try? String(contentsOf: root.appendingPathComponent("\(name)/data/\(file)"), encoding: .utf8)
    }

    func running() -> [PluginLeftovers.Entry] {
        PluginLeftovers(file: root.appendingPathComponent(".running.json")).read()
    }

    func finish() async {
        mounting.stopForExit()
        try? FileManager.default.removeItem(at: base)
    }
}

private let reporting = """
cd "$CLAUDE_PLUGIN_DATA"
env > env.txt
echo "$VELA_EVENT_TOKEN"
if echo x > ../state.json 2>/dev/null; then echo writable > sandbox.txt; else echo denied > sandbox.txt; fi
curl -s -m 5 -H "Authorization: Bearer $VELA_EVENT_TOKEN" -d '{"id":"1","content":"来了"}' "$VELA_EVENT_URL" > reply.txt
cat > /dev/null
"""

@Suite("插件接线:起进程、接入、沙箱、停", .serialized, .timeLimit(.minutes(1)))
struct PluginMountingTests {
    /// 最多等 5 秒
    private func connected(_ fixture: Fixture) async -> Bool {
        for _ in 0..<500 {
            if await fixture.mounting.state(of: "folder-watch") == .connected(services: 1) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("沙箱套不上:照常跑,摘要里一直写着;连着重起只提示一次;提示与摘要都抹过密钥")
    func unsandboxed() async throws {
        let fixture = try Fixture(sandbox: { _ in false },
                                  redact: { $0.replacingOccurrences(of: "folder-watch", with: "[抹]") })
        try fixture.install(script: "cat > /dev/null")
        let first = try #require(await fixture.mounting.reload())
        #expect(first.contains("没套上沙箱") && !first.contains("folder-watch"))
        #expect(fixture.running().count == 1)
        try fixture.install(script: "cat > /dev/null", extra: #","env":{"A":"1"}"#)
        #expect(try #require(await fixture.mounting.reload()).contains("没套上沙箱"))
        #expect(try #require(await fixture.mounting.reload()).contains("没套上沙箱"))
        #expect(fixture.notices.all.filter { $0.contains("没套上沙箱") }.count == 1)
        #expect(!fixture.notices.all.contains { $0.contains("folder-watch") })
        await fixture.finish()
    }

    @Test("写了工具名单的 agent,插件工具和 MCP 工具一样要在名单里")
    func toolAllowlist() async throws {
        let fixture = try Fixture()
        try fixture.install(script: "cat > /dev/null",
                            extra: #","actions":[{"name":"go","description":"走","inputSchema":{"type":"object","properties":{}}}]"#)
        _ = await fixture.mounting.reload()
        func names(_ allowed: Set<String>?) -> [String] {
            let profile = AgentProfile(id: "w", summary: "w", systemPrompt: "p", toolNames: allowed, plugins: ["folder-watch"])
            return fixture.mounting.tools(for: profile, local: CombinedTools([]), caller: .task("t"), handle: { nil }).specs.map(\.name)
        }
        let tool = "mcp__plugin_folder-watch__go"
        #expect(names(nil) == [tool])
        #expect(names(["click"]).isEmpty)
        #expect(names(["mcp__plugin_folder-watch__*"]) == [tool])
        #expect(names([tool]) == [tool])
        await fixture.finish()
    }

    @Test("清单里给模型看的字都清洗过:引用记号换不出东西,看不见的字去掉,说明与整份目录有上限")
    func manifestText() async throws {
        let fixture = try Fixture()
        let long = String(repeating: "长", count: 3000)
        let first = #"{"name":"go","description":"走 ⟦secret:1⟧","inputSchema":{"type":"object","properties":{"#
            + #""a":{"type":"string","description":"甲 ⟦sec\u200eret:2⟧ 零\u200b宽","enum":["⟦secret:3⟧"],"default":"⟦secret:4⟧"},"#
            + #""b":{"type":"object","properties":{"⟦secret:5⟧":{"type":"string"}}},"#
            + #""c":{"type":"string","description":"\#(long)"}}}}"#
        let filler = (0..<60).map { #"{"name":"f\#($0)","description":"\#(String(repeating: "字", count: 1000))","inputSchema":{}}"# }
        try fixture.install(script: "cat > /dev/null", extra: #","actions":[\#(([first] + filler).joined(separator: ","))]"#)
        // 名字排在后面的另一个插件:它的额度不受前一个影响
        try fixture.installOther("z-small", actions: ["x", "y"].map {
            #"{"name":"\#($0)","description":"\#(String(repeating: "短", count: 1000))","inputSchema":{}}"#
        }.joined(separator: ","))
        _ = await fixture.mounting.reload()
        func offered(_ plugins: [String]) -> [ToolSpec] {
            let profile = AgentProfile(id: "w", summary: "w", systemPrompt: "p", plugins: plugins)
            return fixture.mounting.tools(for: profile, local: CombinedTools([]), caller: .main, handle: { nil }).specs
        }
        let small = ["mcp__plugin_z-small__x", "mcp__plugin_z-small__y"]
        #expect(offered(["z-small"]).map(\.name) == small)
        #expect(offered(["folder-watch", "z-small"]).map(\.name).suffix(2) == small[...])
        let specs = offered(["folder-watch"])
        let go = try #require(specs.first { $0.name.hasSuffix("__go") })
        let shown = ([go.description] + go.parameters.map(\.description)).joined(separator: "\n")
        #expect(!shown.contains("⟦") && !shown.contains("\u{200E}") && !shown.contains("\u{200B}"))
        #expect(shown.contains("零宽"))
        #expect(go.parameters.allSatisfy { $0.description.count <= 501 })
        let total = specs.reduce(0) { sum, spec in
            sum + spec.description.count + spec.parameters.reduce(0) { $0 + $1.description.count }
        }
        #expect(total <= 48_000 && specs.count > 10)
        // 没给的写在摘要里;同一批只弹一次
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.contains("folder-watch 的 ") && summary.contains("f59") && summary.contains("说明太长,没给 agent"))
        #expect(!summary.contains("f0、") && !summary.contains("z-small 的"))
        let told = fixture.notices.all.filter { $0.contains("说明太长,没给 agent") }
        #expect(told.count == 1 && told.first?.contains("f59") == true)
        await fixture.finish()
    }

    @Test("一个插件也没有:摘要里没有它,什么也不起")
    func none() async throws {
        let fixture = try Fixture()
        #expect(await fixture.mounting.reload() == nil)
        #expect(fixture.running().isEmpty)
        await fixture.finish()
    }

    @Test("开着的起进程:拿得到地址与令牌,报得进事,改不了 state.json,不继承环境;关掉后进程与令牌都没了")
    func lifecycle() async throws {
        let fixture = try Fixture()
        try fixture.install(script: reporting)
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.hasPrefix("插件:folder-watch 已"))
        #expect(await TestWaits.until { fixture.delivered.all.count == 1 })
        #expect(fixture.delivered.all.first?.type == "plugin.folder-watch")
        #expect(await TestWaits.until { fixture.output("sandbox.txt") != nil && fixture.output("reply.txt") != nil })
        #expect(fixture.output("sandbox.txt") == "denied\n")
        let environment = fixture.output("env.txt") ?? ""
        #expect(environment.contains("HOME=/nowhere") && !environment.contains("XPC_"))
        #expect(await connected(fixture))
        let token = try #require(fixture.watched.all.first)
        // 读日志的任务优先级低,整套并行跑时要多等一会儿
        #expect(await TestWaits.until(within: .seconds(30)) { fixture.logs.all.contains { $0.contains(token) } })
        let pid = try #require(fixture.running().first?.pid)

        try fixture.state(enabled: false)
        #expect(await fixture.mounting.reload() == "插件:folder-watch 没开")
        #expect(kill(pid, 0) != 0)
        #expect(fixture.running().isEmpty)
        #expect(fixture.unwatched.all == [token])
        await fixture.finish()
    }

    @Test("定义变了才重起;应用退出把进程收掉,之后不再起")
    func restartAndExit() async throws {
        let fixture = try Fixture()
        try fixture.install(script: "cat > /dev/null")
        _ = await fixture.mounting.reload()
        let first = try #require(fixture.running().first?.pid)
        _ = await fixture.mounting.reload()
        #expect(fixture.running().map(\.pid) == [first])
        try fixture.install(script: "cat > /dev/null", extra: #","env":{"A":"1"}"#)
        _ = await fixture.mounting.reload()
        let second = try #require(fixture.running().first?.pid)
        #expect(second != first && kill(first, 0) != 0)
        fixture.mounting.stopForExit()
        #expect(await TestWaits.until { kill(second, 0) != 0 })
        await fixture.finish()
    }

    @Test("起不了的写明原因;目录删掉了进程停")
    func blockedAndDeleted() async throws {
        let fixture = try Fixture()
        try fixture.install(script: "cat > /dev/null")
        _ = await fixture.mounting.reload()
        let pid = try #require(fixture.running().first?.pid)
        try FileManager.default.removeItem(at: fixture.code)
        let summary = await fixture.mounting.reload() ?? ""
        #expect(summary.contains("没启动") && summary.contains("找不到文件夹"))
        #expect(kill(pid, 0) != 0)
        await fixture.finish()
    }

    @Test("上次残留的进程:号与启动时刻都对得上才收")
    func leftovers() async throws {
        let base = TestTempRoot.url.appendingPathComponent("plugin-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent(".running.json")
        let sleepers = (0..<2).map { _ in Process() }
        for sleeper in sleepers {
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["30"]
            try sleeper.run()
        }
        defer { sleepers.forEach { $0.terminate() } }
        let leftovers = PluginLeftovers(file: file)
        leftovers.record(sleepers[0].processIdentifier, plugin: "a")
        // 号对、启动时刻对不上:是别的程序拿到了这个号
        let other = sleepers[1].processIdentifier
        let entries = leftovers.read() + [PluginLeftovers.Entry(pid: other, started: 1, plugin: "b")]
        try JSONEncoder().encode(entries).write(to: file)
        leftovers.clean()
        #expect(entries.count == 2)
        #expect(await TestWaits.until { !sleepers[0].isRunning })
        #expect(sleepers[1].isRunning)
        #expect(leftovers.read().isEmpty)
    }
}

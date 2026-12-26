import AgentCore
import Foundation
import Plugins
import Session
import Synchronization
import Testing
import TestTempRoot
import TestWaits
@testable import EventCore
@testable import Vela

private final class Collected<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

/// 不等人的钟:要睡到什么时候,就当已经到了
private final class FastClock: PluginClock {
    private let ahead = Mutex<TimeInterval>(0)

    func now() -> Date { Date().addingTimeInterval(ahead.withLock { $0 }) }

    func sleep(until deadline: Date) async {
        ahead.withLock { $0 = max($0, deadline.timeIntervalSinceNow) }
        await Task.yield()
    }
}

/// 只有 `advance` 能让时间往前走
private final class StepClock: PluginClock {
    private let state = Mutex((ahead: TimeInterval(0), sleepers: [UUID: (Date, CheckedContinuation<Void, Never>)]()))

    func now() -> Date { Date(timeIntervalSince1970: 1_900_000_000 + state.withLock { $0.ahead }) }

    func sleep(until deadline: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let due = state.withLock { state in
                    let now = Date(timeIntervalSince1970: 1_900_000_000 + state.ahead)
                    if deadline <= now || Task.isCancelled { return true }
                    state.sleepers[id] = (deadline, continuation)
                    return false
                }
                if due { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.1.resume()
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due = state.withLock { state in
            state.ahead += seconds
            let now = Date(timeIntervalSince1970: 1_900_000_000 + state.ahead)
            let due = state.sleepers.filter { $0.value.0 <= now }
            due.keys.forEach { state.sleepers[$0] = nil }
            return due.values.map(\.1)
        }
        due.forEach { $0.resume() }
    }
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
    /// 问过几次环境变量
    let asked = Collected<Int>()
    let mounting: PluginMounting

    /// `onAsk`:第几次问环境变量时插一手
    init(sandbox: (@Sendable (String) async -> Bool)? = nil,
         redact: @escaping @Sendable (String) -> String = { $0 },
         clock: (any PluginClock)? = nil, started: Bool = true,
         permissions: PermissionState? = nil,
         onAsk: @escaping @Sendable (Int, URL) -> Void = { _, _ in }) async throws {
        base = TestTempRoot.url.appendingPathComponent("plugin-mounting-\(UUID().uuidString)")
        root = base.appendingPathComponent("plugins")
        code = base.appendingPathComponent("code/folder-watch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (delivered, watched, unwatched, logs, notices) = (delivered, watched, unwatched, logs, notices)
        let (asked, base) = (asked, base)
        var parts = PluginMounting.Parts(
            root: root, home: base,
            environment: {
                asked.add(1)
                onAsk(asked.all.count, base)
                return ["HOME": "/nowhere", "PATH": "/usr/bin:/bin"]
            },
            deliver: { event in
                delivered.add(event)
                return .duplicate
            },
            watch: watched.add, unwatch: unwatched.add, log: logs.add, notice: notices.add)
        if let sandbox { parts.sandboxUsable = sandbox }
        parts.redact = redact
        parts.permissions = permissions
        if let clock { parts.clock = clock }
        mounting = PluginMounting(parts)
        if started { await mounting.start() }
    }

    func install(_ name: String = "folder-watch", script: String, enabled: Bool = true, extra: String = "",
                 command: String = "/bin/sh", top: String = "", values: String = "{}", more: String = "",
                 in folder: URL? = nil) throws {
        let code = folder ?? code
        let manifest = code.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let service = #"{"command":"\#(command)","args":["${CLAUDE_PLUGIN_ROOT}/run.sh"]\#(extra)}"#
        let json = #"{"name":"\#(name)",\#(top)"services":{"watch":\#(service)\#(more)}}"#
        try Data(json.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: code.appendingPathComponent("run.sh"))
        try state(name, enabled: enabled, values: values, path: code)
    }

    func state(_ name: String = "folder-watch", enabled: Bool, values: String = "{}", path: URL? = nil) throws {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = #"{"version":1,"source":{"kind":"folder","path":"\#((path ?? code).path)"},"enabled":\#(enabled),"values":\#(values)}"#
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

/// 占住 127.0.0.1 的一个端口
private struct Occupied: Sendable {
    let descriptor: Int32

    func release() { close(descriptor) }

    /// 原来的监听放手要一会儿:最多试 5 秒
    static func port(_ port: UInt16) async -> Occupied? {
        for _ in 0..<250 {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            // 旧连接还挂在 TIME_WAIT 上时也占得住
            var reuse: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0, listen(descriptor, 1) == 0 { return Occupied(descriptor: descriptor) }
            close(descriptor)
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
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
    @Test("插件换了参数:重扫时撤它的同意,退出后改的重启也认得出")
    func changedPluginForgetsConsent() async throws {
        let permissions = PermissionState()
        let fixture = try await Fixture(started: false, permissions: permissions)
        try fixture.install(script: "cat > /dev/null", enabled: false)
        await fixture.mounting.start()
        permissions.allowAlways("mcp-tool:plugin_folder-watch/x")
        _ = await fixture.mounting.reload()
        #expect(permissions.alwaysRules == ["mcp-tool:plugin_folder-watch/x"])
        let restarted = PermissionState(alwaysRules: permissions.alwaysRules, definitions: permissions.definitions)
        try fixture.install(script: "cat > /dev/null", enabled: false, values: #"{"k":"v"}"#)
        _ = ConsentDefinitions.reconcile(plugins: await PluginStore(root: fixture.root).installed(), in: restarted)
        #expect(restarted.alwaysRules.isEmpty)
        _ = await fixture.mounting.reload()
        #expect(permissions.alwaysRules.isEmpty)
        await fixture.finish()
    }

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
        let fixture = try await Fixture(sandbox: { _ in false },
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

    @Test("两个进程一个没套上、后一个套上了:摘要里仍写着;重起后都套上了才不写")
    func partlySandboxed() async throws {
        let probes = Collected<Int>()
        let fixture = try await Fixture(sandbox: { _ in
            probes.add(1)
            return probes.all.count > 1
        })
        let other = #","other":{"command":"/bin/cat"}"#
        try fixture.install(script: "cat > /dev/null", more: other)
        let first = try #require(await fixture.mounting.reload())
        #expect(probes.all.count == 2)
        #expect(first.contains("没套上沙箱"), "\(first)")
        try fixture.install(script: "cat > /dev/null", extra: #","env":{"A":"1"}"#, more: other)
        let second = try #require(await fixture.mounting.reload())
        #expect(!second.contains("没套上沙箱"), "\(second)")
        await fixture.finish()
    }

    /// 一个敏感参数 `token`
    private let tokenParameter = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true}},"#

    @Test("失败原因、提示、摘要里的敏感参数值换成参数名", arguments: ["horse-battery-7", "123456", "abcd"])
    func sensitiveInFailures(value: String) async throws {
        let fixture = try await Fixture(clock: FastClock())
        try fixture.install(script: "cat > /dev/null", command: "no-such-${user_config.token}",
                            top: tokenParameter, values: #"{"token":"\#(value)"}"#)
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.contains("no-such-(token)") && !summary.contains(value), "\(summary)")
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.notices.all.contains { $0.contains("停下了") } })
        #expect(fixture.notices.all.allSatisfy { !$0.contains(value) }, "\(fixture.notices.all)")
        await fixture.finish()
    }

    @Test("插件自己打的日志同样换掉;不到 4 个字的值不换")
    func sensitiveInLogs() async throws {
        let fixture = try await Fixture()
        let script = #"echo "key=$KEY short=$SHORT"; cat > /dev/null"#
        let parameters = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true},"#
            + #""pin":{"type":"string","title":"p","description":"d","sensitive":true}},"#
        try fixture.install(script: script, extra: #","env":{"KEY":"${user_config.token}","SHORT":"${user_config.pin}"}"#,
                            top: parameters, values: #"{"token":"horse-battery-7","pin":"abc"}"#)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until { fixture.logs.all.contains { $0.contains("key=") } })
        #expect(fixture.logs.all.contains { $0.hasSuffix("key=(token) short=abc") }, "\(fixture.logs.all)")
        // 改了值之后,旧进程晚到的字里还是旧值:旧的照样换
        try fixture.install(script: #"echo "old=horse-battery-7"; cat > /dev/null"#, top: parameters,
                            values: #"{"token":"another-value","pin":"abc"}"#)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until { fixture.logs.all.contains { $0.hasSuffix("old=(token)") } }, "\(fixture.logs.all)")
        await fixture.finish()
    }

    @Test("写了工具名单的 agent,插件工具和 MCP 工具一样要在名单里")
    func toolAllowlist() async throws {
        let fixture = try await Fixture()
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
        let fixture = try await Fixture()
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
        let fixture = try await Fixture()
        #expect(await fixture.mounting.reload() == nil)
        #expect(fixture.running().isEmpty)
        await fixture.finish()
    }

    @Test("开着的起进程:拿得到地址与令牌,报得进事,改不了 state.json,不继承环境;关掉后进程与令牌都没了")
    func lifecycle() async throws {
        let fixture = try await Fixture()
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
        let fixture = try await Fixture()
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
        let fixture = try await Fixture()
        try fixture.install(script: "cat > /dev/null")
        _ = await fixture.mounting.reload()
        let pid = try #require(fixture.running().first?.pid)
        try FileManager.default.removeItem(at: fixture.code)
        let summary = await fixture.mounting.reload() ?? ""
        #expect(summary.contains("没启动") && summary.contains("找不到文件夹"))
        #expect(kill(pid, 0) != 0)
        await fixture.finish()
    }

    @Test("改了 source.path 再 /reload:在新文件夹里跑")
    func movedSource() async throws {
        let fixture = try await Fixture()
        let script = #"pwd > "$CLAUDE_PLUGIN_DATA/where"; cat > /dev/null"#
        try fixture.install(script: script)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until { fixture.output("where")?.hasSuffix("/folder-watch\n") == true })
        try fixture.install(script: script, in: fixture.base.appendingPathComponent("code/moved"))
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until { fixture.output("where")?.hasSuffix("/moved\n") == true })
        await fixture.finish()
    }

    @Test("一个插件也没有:不取环境变量(取一次要起一回登录 shell)")
    func nothingInstalled() async throws {
        let fixture = try await Fixture()
        _ = await fixture.mounting.reload()
        #expect(fixture.asked.all.isEmpty)
        await fixture.finish()
    }

    @Test("start 之前来的 /reload 不起进程;start 时先清上次残留的")
    func reloadBeforeStart() async throws {
        let fixture = try await Fixture(started: false)
        try fixture.install(script: "cat > /dev/null")
        let stale = Process()
        stale.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stale.arguments = ["30"]
        try stale.run()
        defer { stale.terminate() }
        PluginLeftovers(file: fixture.root.appendingPathComponent(".running.json")).record(stale.processIdentifier, plugin: "old")
        #expect(await fixture.mounting.reload() == nil)
        #expect(await fixture.mounting.state(of: "folder-watch") == nil)
        #expect(stale.isRunning)
        await fixture.mounting.start()
        #expect(await TestWaits.until { !stale.isRunning })
        let pid = try #require(fixture.running().first?.pid)
        #expect(fixture.running().count == 1 && kill(pid, 0) == 0)
        await fixture.finish()
    }

    @Test("命令找不到:说人话", arguments: [
        ("no-such-tool-xyz", "在 PATH 里找不到命令「no-such-tool-xyz」"),
        ("./missing", "「./missing」不存在"),
        ("./run.sh", "「./run.sh」没有执行权限"),
    ])
    func missingCommand(command: String, reason: String) async throws {
        let fixture = try await Fixture()
        try fixture.install(script: "cat > /dev/null", command: command)
        let summary = await fixture.mounting.reload() ?? ""
        #expect(summary.contains(reason), "\(summary)")
        await fixture.finish()
    }

    @Test("data 是指到别处的链接:不起", arguments: ["elsewhere", "plugins/folder-watch/other"])
    func linkedData(target: String) async throws {
        let fixture = try await Fixture()
        try fixture.install(script: #"echo x > "$CLAUDE_PLUGIN_DATA/ran"; cat > /dev/null"#)
        let real = fixture.base.appendingPathComponent(target)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("folder-watch/data"),
                                                   withDestinationURL: real)
        let summary = await fixture.mounting.reload() ?? ""
        #expect(summary.contains("data 不是一个真目录"), "\(summary)")
        #expect(fixture.running().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: real.appendingPathComponent("ran").path))
        await fixture.finish()
    }

    @Test("检查过之后 data 被换成链接:链接指到的地方照样写不进")
    func swappedData() async throws {
        // 第二次问环境变量是在拉起进程的路上
        let fixture = try await Fixture(onAsk: { count, base in
            guard count == 2 else { return }
            let data = base.appendingPathComponent("plugins/folder-watch/data")
            try? FileManager.default.removeItem(at: data)
            try? FileManager.default.createSymbolicLink(at: data, withDestinationURL: base.appendingPathComponent(".ssh"))
        })
        let victim = fixture.base.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try fixture.install(script: #"echo x > "$CLAUDE_PLUGIN_DATA/planted"; echo tried; cat > /dev/null"#)
        _ = await fixture.mounting.reload()
        _ = await TestWaits.until(within: .seconds(5)) { fixture.logs.all.contains { $0.contains("tried") } }
        #expect(!FileManager.default.fileExists(atPath: victim.appendingPathComponent("planted").path))
        await fixture.finish()
    }

    @Test("服务断开:它手上没活时,排着的那件当场撤下")
    func disconnectWithdraws() async throws {
        let clock = StepClock()
        let fixture = try await Fixture(clock: clock)
        // 挂一次就自己断开,之后不再来领
        try fixture.install(script: #"""
        curl -s -m 1 -H "Authorization: Bearer $VELA_EVENT_TOKEN" "$VELA_EVENT_URL" > /dev/null
        echo gone
        cat > /dev/null
        """#, extra: #","actions":[{"name":"go","description":"走","inputSchema":{}}]"#)
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        await fixture.mounting.connect(to: hub, boundary: 0)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.logs.all.contains { $0.contains("gone") } })
        #expect(await connected(fixture))
        let said = SourceEvent(id: "u1", type: "action.x.said", summary: "话", body: .object([:]))
        let root = try #require(await hub.submit(said, from: "main").recorded)
        let handle = EmitHandle(nodeID: "main", event: root, hub: hub)
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "p", plugins: ["folder-watch"])
        let tools = fixture.mounting.tools(for: profile, local: CombinedTools([]), caller: .main, handle: { handle })
        let sent = try await tools.execute(ToolCall(id: "c", name: "mcp__plugin_folder-watch__go", arguments: .object([:])))
        #expect(sent.detail.contains("还没有结果"), "\(sent.detail)")
        func failures() -> [SubscriberEvent] { (try? store.events(ofType: "outcome.failed.*").events) ?? [] }
        // 等插件节点收下、排上了队,再拨钟:拨早了它当场就按「没接入」处理
        #expect(await TestWaits.until {
            (try? store.deliveries(for: PluginRoutes.nodeID, states: [.pending]).isEmpty) == true
        })
        // 钟每次只拨过断开的宽限,远不到动作自己的时限
        for _ in 0..<5 where failures().isEmpty {
            clock.advance(11)
            _ = await TestWaits.until(within: .seconds(2)) { !failures().isEmpty }
        }
        let messages = failures().map { MainAgentPort.fields($0.body)["message"] ?? "" }
        #expect(messages.count == 1 && messages.first?.contains("断开了") == true, "\(sent.detail) | \(messages)")
        await fixture.finish()
    }

    @Test("敏感参数交给遮盖层")
    func secretsAreWatched() async throws {
        let fixture = try await Fixture()
        let parameter = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true}},"#
        try fixture.install(script: "cat > /dev/null", top: parameter, values: #"{"token":"s3cret-value"}"#)
        _ = await fixture.mounting.reload()
        #expect(fixture.watched.all.contains("s3cret-value"))
        await fixture.finish()
    }

    @Test("退到第 5 次停下的:/reload 能重起")
    func reloadRevivesStopped() async throws {
        let fixture = try await Fixture(clock: FastClock())
        try fixture.install(script: #"echo x >> "$CLAUDE_PLUGIN_DATA/runs"; exit 1"#)
        _ = await fixture.mounting.reload()
        func runs() -> Int { fixture.output("runs")?.split(separator: "\n").count ?? 0 }
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.notices.all.contains { $0.contains("停下了") } })
        #expect(runs() == 5)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until(within: .seconds(20)) { runs() == 10 })
        await fixture.finish()
    }

    @Test("监听断了、原端口被人占了:换端口,插件重起后报得进事")
    func listenerMovesPort() async throws {
        let fixture = try await Fixture()
        try fixture.install(script: #"""
        echo "$VELA_EVENT_URL" >> "$CLAUDE_PLUGIN_DATA/urls"
        curl -s -m 5 -H "Authorization: Bearer $VELA_EVENT_TOKEN" -d '{"id":"1","content":"x"}' "$VELA_EVENT_URL" > /dev/null
        cat > /dev/null
        """#)
        _ = await fixture.mounting.reload()
        func urls() -> [String] { fixture.output("urls")?.split(separator: "\n").map(String.init) ?? [] }
        #expect(await TestWaits.until { fixture.delivered.all.count == 1 })
        let port = try #require(urls().first.flatMap { URL(string: $0)?.port })
        let source = try #require(fixture.mounting.eventSource)
        source.stop()
        let taken = try #require(await Occupied.port(UInt16(port)))
        defer { taken.release() }
        await fixture.mounting.listenerFailed()
        #expect(await TestWaits.until { fixture.delivered.all.count == 2 })
        #expect(urls().count == 2 && urls().last != urls().first)
        await fixture.finish()
    }

    @Test("应用退出收过之后,名册不收新进程")
    func rosterStaysClosed() throws {
        let processes = PluginProcesses()
        processes.terminateAll()
        let late = try PluginProcess(.init(executable: "/bin/sleep", arguments: ["30"], environment: [:],
                                           directory: URL(fileURLWithPath: "/tmp")), onLine: { _ in }, onExit: { _ in })
        defer { PluginProcess.terminate([late]) }
        #expect(!processes.add(late))
    }

    @Test("上次残留的:组长收到 SIGTERM 就退、子进程不理的,整组收掉")
    func leftoverChildren() async throws {
        let base = TestTempRoot.url.appendingPathComponent("plugin-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let (leader, output) = (Process(), Pipe())
        leader.executableURL = URL(fileURLWithPath: "/bin/sh")
        leader.arguments = ["-c", "(trap '' TERM; exec sleep 30) >/dev/null 2>&1 & echo $!; exec sleep 30"]
        leader.standardOutput = output
        try leader.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let child = try #require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(child, SIGKILL) }
        // 等子进程装好 trap、换成 sleep
        try await Task.sleep(for: .milliseconds(300))
        let leftovers = PluginLeftovers(file: base.appendingPathComponent(".running.json"))
        leftovers.record(leader.processIdentifier, plugin: "a")
        leftovers.clean()
        #expect(await TestWaits.until { kill(child, 0) != 0 })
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

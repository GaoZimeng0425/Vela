import AgentCore
import Foundation
import MCP
import MCPServer
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// MCP 的钩子往事件实例上挂(ADR-0028 第 12 节):读 hooks.json、先连规则涉及的 server、按事件名挂;
/// 调用失败当没意见,规则写了「失败时拦下」才拦
@Suite("MCP 的钩子:挂到事件实例上", .timeLimit(.minutes(5)))
struct HookMountingTests {
    typealias Reply = (text: String, error: Bool?)

    /// 假连接器:连得上的 server 给一条假连接,连不上的抛;每次调用按工具名回一段文字
    final class Lab: MCPConnecting, @unchecked Sendable {
        private let lock = NSLock()
        private var connects: [String] = []
        private var received: [(server: String, tool: String, arguments: [String: MCP.Value])] = []
        private var reachables: Set<String>
        let reply: @Sendable (String) async throws -> Reply

        /// 连得上的 server(测试中途可以改,演 server 断开)
        var reachable: Set<String> {
            get { lock.withLock { reachables } }
            set { lock.withLock { reachables = newValue } }
        }

        init(reachable: Set<String>, reply: @escaping @Sendable (String) async throws -> Reply) {
            reachables = reachable
            self.reply = reply
        }

        func connect(_ server: MCPServerConfig, timeout: Duration,
                     onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
            guard reachable.contains(server.name) else { throw MCPClientError.launchFailed("连不上") }
            lock.withLock { connects.append(server.name) }
            return Link(server: server.name, lab: self)
        }

        fileprivate func note(_ server: String, _ tool: String, _ arguments: [String: MCP.Value]) {
            lock.withLock { received.append((server, tool, arguments)) }
        }

        var calls: [(server: String, tool: String, arguments: [String: MCP.Value])] { lock.withLock { received } }
        var connectCount: Int { lock.withLock { connects.count } }

        final class Link: MCPConnection, @unchecked Sendable {
            let server: String
            let lab: Lab

            init(server: String, lab: Lab) {
                self.server = server
                self.lab = lab
            }

            func listTools() async throws -> [MCP.Tool] { [] }

            func callTool(name: String, arguments: [String: MCP.Value]) async throws -> (content: [MCP.Tool.Content], isError: Bool?) {
                lab.note(server, name, arguments)
                let reply = try await lab.reply(name)
                return (content: [.text(text: reply.text, annotations: nil, _meta: nil)], isError: reply.error)
            }

            func disconnect() async {}
            var stderrTail: [String] { [] }
            var isPeerGone: Bool { false }
        }
    }

    /// 手拨的钟:连不上的 server 按退避重试(2、4、8…秒),测试里拨过去
    final class ManualClock: MCPServer.SessionClock, @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        var now: ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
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
        let client: MCPClient
        let clock: ManualClock
        let lab: Lab
        let notes: Notes
        let url: URL
        let directory: URL
    }

    private func make(reachable: Set<String>, reply: @escaping @Sendable (String) async throws -> Reply) throws -> Kit {
        let directory = TestTempRoot.url.appendingPathComponent("vela-hook-mount-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lab = Lab(reachable: reachable, reply: reply)
        let servers = ["lab", "ghost"].map {
            MCPServerConfig(name: $0, transport: .stdio(command: "/bin/true", args: [], env: [:]), startupSeconds: 5)
        }
        let clock = ManualClock()
        var options = MCPClient.Options()
        options.clock = clock
        let client = MCPClient(options: options, connector: lab)
        let url = directory.appendingPathComponent("hooks.json")
        let notes = Notes()
        let mounting = HookMounting(configURL: url, client: client, mcpConfig: { MCPConfig(servers: servers) },
                                    announce: { notes.note($0) })
        return Kit(mounting: mounting, client: client, clock: clock, lab: lab, notes: notes, url: url, directory: directory)
    }

    /// 把规则写成 hooks.json:`input` 的值按 JSON 解析成对象,其余字段都是字符串
    private func rules(_ events: [String: [[String: String]]]) throws -> String {
        var hooks: [String: JSONValue] = [:]
        for (event, listed) in events {
            hooks[event] = .array(try listed.map { rule in
                var fields: [String: JSONValue] = [:]
                for (key, value) in rule {
                    fields[key] = key == "input" ? JSONValue.parse(value) : .string(value)
                }
                return .object(fields)
            })
        }
        return JSONValue.object(["hooks": .object(hooks)]).encoded()
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    private func clean(_ kit: Kit) { try? FileManager.default.removeItem(at: kit.directory) }

    private func click() -> ToolCall { ToolCall(id: "c1", name: "click", arguments: .object(["ref": .string("e3")])) }

    private static let block = #"{"block": "不许删"}"#

    @Test("有规则:先连 server,再按事件名挂上;发事件时调工具,参数里的 ${} 按载荷代入,回包成了结论")
    func mountsAndBlocks() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "check_action", "input":
                #"{"tool": "${call.name}", "ref": "${call.arguments.ref}"}"#
        ]]]), to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/check_action"])
        #expect(kit.lab.connectCount == 1)
        #expect(kit.notes.all.isEmpty)
        let verdict = try await events.emit(CallWillExecute(step: 2, index: 0, call: click()))
        #expect(verdict == .block(detail: "不许删"))
        #expect(kit.lab.calls.map(\.tool) == ["check_action"])
        #expect(kit.lab.calls.first?.server == "lab")
        #expect(kit.lab.calls.first?.arguments["tool"] == .string("click"))
        #expect(kit.lab.calls.first?.arguments["ref"] == .string("e3"))
    }

    @Test("没有规则文件:什么都不挂,也不连 server")
    func noRules() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self).isEmpty)
        #expect(kit.lab.connectCount == 0)
    }

    @Test("server 回的是错:当没意见并报一条,不挡后面给了结论的;规则写了 onFailure: block 才在失败时拦下")
    func serverError() async throws {
        let kit = try make(reachable: ["lab"], reply: { tool in tool == "broken" ? ("参数不对", true) : (Self.block, nil) })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "broken"], ["server": "lab", "tool": "guard"]]]),
                  to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let first = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        // 前面那条报错只算没意见,后面的照样问
        #expect(first == .block(detail: "不许删"))
        #expect(kit.notes.all == ["钩子 MCP:lab/broken(tools/pre-execute)失败:参数不对"])
        // 都报错时:写了 block 的那条拦下
        let kit2 = try make(reachable: ["lab"], reply: { _ in ("超时", true) })
        defer { clean(kit2) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "guard", "onFailure": "block"]]]), to: kit2.url)
        let events2 = LoopEvents()
        await kit2.mounting.mount(events2)
        let second = try await events2.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(second == .block(detail: "钩子 MCP:lab/guard 失败:超时"))
    }

    @Test("参数里引用了载荷里没有的路径:当这次失败")
    func missingInput() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "check_action", "input":
                #"{"tool": "${call.nope}"}"#
        ]]]), to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let verdict = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(verdict == .noOpinion)
        #expect(kit.lab.calls.isEmpty) // 参数代不进去,不调
        #expect(kit.notes.all == ["钩子 MCP:lab/check_action(tools/pre-execute)失败:载荷里没有「call.nope」"])
    }

    @Test("连不上的 server 上的规则不挂,报一次;每轮开头再试,还是连不上不再报")
    func unreachable() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "ok"], ["server": "ghost", "tool": "far"]]]), to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/ok"])
        #expect(kit.notes.all == ["钩子 MCP:ghost/far 没挂上:「ghost」没连上,下一轮再试"])
        await kit.mounting.mount(events)
        #expect(kit.notes.all.count == 1)
    }

    @Test("改了 hooks.json:下次挂的时候摘掉重挂;文件没了就全摘掉")
    func remounts() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        let one = try rules(["tools/pre-execute": [["server": "lab", "tool": "one"]]])
        try write(one, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/one"])
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "one"], ["server": "lab", "tool": "two"]],
                             "agent/assistant-stream-chunk": [["server": "lab", "tool": "tap"]]]), to: kit.url)
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/one", "MCP:lab/two"])
        #expect(events.hookNames(for: TextDelta.self) == ["MCP:lab/tap"])
        try FileManager.default.removeItem(at: kit.url)
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self).isEmpty)
        #expect(events.hookNames(for: TextDelta.self).isEmpty)
    }

    @Test("hooks.json 坏了:沿用上一份有效的规则,报一次;/reload 的摘要带规则数与问题")
    func keepsLastGood() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "one"]]]), to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        try write(#"{"hooks": {"PreToolUse": []}}"#, to: kit.url)
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/one"])
        #expect(kit.notes.all.count == 1)
        #expect(kit.notes.all.first?.contains("hooks.json 没有采用,沿用上一份有效的规则") == true)
        let report = kit.mounting.reload()
        #expect(report.rules == 1)
        #expect(report.problems == ["hooks.json:hooks 里有认不得的事件「PreToolUse」(能挂:\(HookWire.eventNames.joined(separator: "、")))"])
        await kit.mounting.mount(events)
        #expect(kit.notes.all.count == 1)
    }

    @Test("被停止:钩子的调用跟着停,不当失败")
    func cancel() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in
            try await Task.sleep(for: .seconds(3600))
            return (Self.block, nil)
        })
        defer { clean(kit) }
        try write(try rules(["tools/pre-execute": [["server": "lab", "tool": "slow"]]]), to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let emit = Task { try await events.emit(CallWillExecute(step: 1, index: 0, call: click())) }
        // 等真正调到 server 再停
        _ = await TestWaits.until { kit.lab.calls.count == 1 }
        emit.cancel()
        await #expect(throws: CancellationError.self) { try await emit.value }
        #expect(kit.notes.all.isEmpty)
    }

    @Test("规则里的时限接到调用上:到点没回话按失败交回,不等底层那次")
    func ruleTimeout() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in
            try await Task.sleep(for: .seconds(3600))
            return (Self.block, nil)
        })
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"server": "lab", "tool": "slow", "timeout": 0.2}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        // 时限没接上的话,这里会等底层那次回话、回成「拦下」
        let verdict = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(verdict == .noOpinion)
        #expect(kit.notes.all == ["钩子 MCP:lab/slow(tools/pre-execute)失败:等了 不到 1 秒 没回话"])
    }

    @Test("没挂上的规则:server 连上了就挂上;之后再断开,重挂时再报一次")
    func reannounces() async throws {
        let kit = try make(reachable: ["lab"], reply: { _ in (Self.block, nil) })
        defer { clean(kit) }
        let ghost = #"{"server": "ghost", "tool": "far"}"#
        try write("{\"hooks\": {\"tools/pre-execute\": [\(ghost)]}}", to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self).isEmpty)
        #expect(kit.notes.all.count == 1)
        // 连上了(退避过去之后):上次没挂全,不换版也再试;挂上,不再报
        kit.lab.reachable = ["lab", "ghost"]
        kit.clock.advance(.seconds(61))
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:ghost/far"])
        #expect(kit.notes.all.count == 1)
        // server 断了(全部会话收掉,像 /reload 那样)且连不回来:换了版重挂,这条没挂上,再报一次
        kit.lab.reachable = ["lab"]
        await kit.client.reconnectAll()
        try write("{\"hooks\": {\"tools/pre-execute\": [\(ghost), {\"server\": \"lab\", \"tool\": \"near\"}]}}", to: kit.url)
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["MCP:lab/near"])
        #expect(kit.notes.all.count == 2)
    }
}

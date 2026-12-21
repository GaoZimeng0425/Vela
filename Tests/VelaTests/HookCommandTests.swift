import AgentCore
import CommonTools
import Foundation
import MCPServer
import ProcessRunner
import Testing
@testable import Vela

/// 跑命令那种钩子(ADR-0028 第 15 节):按事件名挂上、不连 server;事件载荷的 JSON 写在命令的标准输入上,
/// 标准输出按 MCP 钩子同一条路翻译;什么都没输出 = 没有意见;非零退出与超时在适配器里接住当没意见,写了 onFailure: block 才拦
@Suite("钩子规则:跑命令", .timeLimit(.minutes(1)))
struct HookCommandTests {
    /// 假的命令执行器:记下每次跑的命令与时限,按预置的剧本回(不起真命令)
    final class Lab: ScriptRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var runs: [(command: String, timeout: Duration)] = []
        private let reply: @Sendable (String) async throws -> ScriptResult

        init(reply: @escaping @Sendable (String) async throws -> ScriptResult) {
            self.reply = reply
        }

        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            lock.withLock { runs.append((command, timeout)) }
            return try await reply(command)
        }

        var calls: [(command: String, timeout: Duration)] { lock.withLock { runs } }
    }

    /// 报出来的提示
    final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func note(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    /// 命令执行时读到的标准输入(载荷经临时文件进 stdin,只能趁命令在跑时读)
    final class Captured: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ text: String) { lock.withLock { value = text } }
        var current: String? { lock.withLock { value } }
    }

    struct Kit {
        let mounting: HookMounting
        let lab: Lab
        let notes: Notes
        let url: URL
        let directory: URL
    }

    private func make(_ reply: @escaping @Sendable (String) async throws -> ScriptResult) throws -> Kit {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-hook-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lab = Lab(reply: reply)
        let notes = Notes()
        let mounting = HookMounting(configURL: directory.appendingPathComponent("hooks.json"), client: MCPClient(),
                                    mcpConfig: { MCPConfig(servers: []) }, announce: { notes.note($0) }, runner: lab)
        return Kit(mounting: mounting, lab: lab, notes: notes, url: directory.appendingPathComponent("hooks.json"),
                   directory: directory)
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    private func clean(_ kit: Kit) { try? FileManager.default.removeItem(at: kit.directory) }

    private func click() -> ToolCall { ToolCall(id: "c1", name: "click", arguments: .object(["ref": .string("e3")])) }

    /// 组出来的命令长这样:`exec < '<载荷文件>'` 一行,换行后是规则里的命令;取中间那个文件路径
    private static func payloadPath(of command: String) -> String? {
        guard command.hasPrefix("exec < '") else { return nil }
        let rest = command.dropFirst("exec < '".count)
        guard let close = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<close])
    }

    @Test("命令规则按事件名挂上,不连任何 server;发事件时跑那条命令,时限用规则里的")
    func mountsAndRuns() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 0, output: "") }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"type": "command", "command": "vela-notify started", "timeout": 0.25}]}}"#,
                  to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["命令:vela-notify started"])
        let verdict = try await events.emit(CallWillExecute(step: 2, index: 0, call: click()))
        #expect(verdict == .noOpinion)
        #expect(kit.lab.calls.count == 1)
        #expect(kit.lab.calls[0].command.hasSuffix("\nvela-notify started"))
        #expect(kit.lab.calls[0].timeout == .milliseconds(250))
        #expect(kit.notes.all.isEmpty)
    }

    @Test("事件载荷的 JSON 写在命令的标准输入上:exec < 临时文件,内容就是这份事件的载荷")
    func stdinPayload() async throws {
        let event = CallWillExecute(step: 2, index: 0, call: click())
        let captured = Captured()
        let kit = try make { command in
            guard let path = Self.payloadPath(of: command) else { return ScriptResult(exitCode: 0, output: "") }
            captured.set(String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self))
            return ScriptResult(exitCode: 0, output: "")
        }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "cat"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        _ = try await events.emit(event)
        #expect(captured.current == event.hookInput.encoded())
    }

    @Test("载荷临时文件只有本人可读写(0600)")
    func tempFilePermissions() async throws {
        let captured = Captured()
        let kit = try make { command in
            guard let path = Self.payloadPath(of: command) else { return ScriptResult(exitCode: 0, output: "") }
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let mode = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
            captured.set(String(mode, radix: 8))
            return ScriptResult(exitCode: 0, output: "")
        }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "cat"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        _ = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(captured.current == "600")
    }

    @Test("非零退出的报错带输出尾部:超过 200 字截断,前面带省略号")
    func exitReasonTail() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 1, output: String(repeating: "x", count: 300)) }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "guard"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        _ = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(kit.notes.all == ["钩子 命令:guard(tools/pre-execute)失败:退出码 1:…\(String(repeating: "x", count: 200))"])
    }

    @Test("标准输出按 MCP 钩子同一条路翻译:回执 JSON 成结论;翻译不成报一条当没意见")
    func replyTranslation() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 0, output: #"{"block": "不许删"}"#) }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "echo"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let verdict = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(verdict == .block(detail: "不许删"))
        #expect(kit.notes.all.isEmpty)

        let kit2 = try make { _ in ScriptResult(exitCode: 0, output: "做了,但这不是 JSON") }
        defer { clean(kit2) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "echo"}]}}"#, to: kit2.url)
        let events2 = LoopEvents()
        await kit2.mounting.mount(events2)
        let second = try await events2.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(second == .noOpinion)
        #expect(kit2.notes.all == ["钩子 命令:echo(tools/pre-execute):回包不是一个 JSON 对象"])
    }

    @Test("什么都没输出 = 没有意见,不报")
    func noOutput() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 0, output: "") }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "true"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let first = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(first == .noOpinion)
        #expect(kit.notes.all.isEmpty)
        // 只有空白的输出一样
        let kit2 = try make { _ in ScriptResult(exitCode: 0, output: "  \n") }
        defer { clean(kit2) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "true"}]}}"#, to: kit2.url)
        let events2 = LoopEvents()
        await kit2.mounting.mount(events2)
        let second = try await events2.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(second == .noOpinion)
        #expect(kit2.notes.all.isEmpty)
    }

    @Test("非零退出当失败并报一条,循环照常走;规则写了 onFailure: block 才拦下")
    func nonzeroExit() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 1, output: "no such file\nat line 2") }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "guard"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let verdict = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(verdict == .noOpinion)
        #expect(kit.notes.all == ["钩子 命令:guard(tools/pre-execute)失败:退出码 1:no such file at line 2"])

        let kit2 = try make { _ in ScriptResult(exitCode: 1, output: "") }
        defer { clean(kit2) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "guard", "onFailure": "block"}]}}"#, to: kit2.url)
        let events2 = LoopEvents()
        await kit2.mounting.mount(events2)
        let second = try await events2.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(second == .block(detail: "钩子 命令:guard 失败:退出码 1"))
    }

    @Test("超时当失败并报一条;起不来也一样")
    func timeoutAndLaunch() async throws {
        let kit = try make { _ in throw ProcessRunError.timedOut }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "slow", "timeout": 0.25}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        let verdict = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(verdict == .noOpinion)
        #expect(kit.notes.all == ["钩子 命令:slow(tools/pre-execute)失败:等了 不到 1 秒 没结束,已终止"])

        let kit2 = try make { _ in throw ProcessRunError.launchFailed("/bin/zsh: 不在") }
        defer { clean(kit2) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "guard", "onFailure": "block"}]}}"#, to: kit2.url)
        let events2 = LoopEvents()
        await kit2.mounting.mount(events2)
        let second = try await events2.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(second == .block(detail: "钩子 命令:guard 失败:启动 shell 失败:/bin/zsh: 不在"))
    }

    @Test("被停止:命令跟着停,不当失败")
    func cancel() async throws {
        let kit = try make { _ in throw CancellationError() }
        defer { clean(kit) }
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "long"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        await #expect(throws: CancellationError.self) {
            try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        }
        #expect(kit.notes.all.isEmpty)
    }

    @Test("挂在通知类的时刻上:命令照跑,输出不看")
    func notifyEvent() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 0, output: "随便什么") }
        defer { clean(kit) }
        try write(#"{"hooks": {"agent/assistant-stream-chunk": [{"command": "tap"}]}}"#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        try await events.emit(TextDelta("一段"))
        #expect(kit.lab.calls.count == 1)
        #expect(kit.notes.all.isEmpty)
    }

    @Test("混着写:连不上的 server 的规则不挂并报一次,命令的照常挂;改了文件重挂")
    func mixedAndRemounts() async throws {
        let kit = try make { _ in ScriptResult(exitCode: 0, output: "") }
        defer { clean(kit) }
        try write(#"""
            {"hooks": {"tools/pre-execute": [
                {"server": "ghost", "tool": "far"},
                {"command": "vela-notify started"}
            ]}}
            """#, to: kit.url)
        let events = LoopEvents()
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["命令:vela-notify started"])
        #expect(kit.notes.all == ["钩子 MCP:ghost/far 没挂上:「ghost」没连上,下一轮再试"])
        try write(#"{"hooks": {"tools/pre-execute": [{"command": "vela-notify ended"}]}}"#, to: kit.url)
        await kit.mounting.mount(events)
        #expect(events.hookNames(for: CallWillExecute.self) == ["命令:vela-notify ended"])
    }

    @Test("真 shell 冒烟:载荷经标准输入进命令,命令回的 skip 生效")
    func realShellSmoke() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-hook-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = Notes()
        // 真实现:用户的登录 shell。命令从标准输入里认出载荷里有 step,回「这次不压」
        let mounting = HookMounting(configURL: directory.appendingPathComponent("hooks.json"), client: MCPClient(),
                                    mcpConfig: { MCPConfig(servers: []) }, announce: { notes.note($0) })
        try write(#"{"hooks": {"agent/pre-compaction": [{"command": "grep -q step && echo '{\"skip\": true}'"}]}}"#,
                  to: directory.appendingPathComponent("hooks.json"))
        let events = LoopEvents()
        await mounting.mount(events)
        let verdict = try await events.emit(CompactionWillRun(step: 1, envelope: RequestEnvelope(system: "系统提示词")))
        #expect(verdict == .skipCompaction)
        #expect(notes.all.isEmpty)
    }
}

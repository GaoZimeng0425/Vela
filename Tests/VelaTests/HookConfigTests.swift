import AgentCore
import Foundation
import Testing
@testable import Vela

/// `~/.vela/hooks.json`:规则怎么解析(认不得的都算错)、文件怎么读(有错沿用上一份)、参数里的 `${路径}` 怎么代入(ADR-0028 第 12 节)
@Suite("钩子规则:hooks.json", .timeLimit(.minutes(1)))
struct HookConfigTests {
    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    private func parse(_ json: String) -> Result<HookConfig, HookConfigErrors> {
        HookConfig.parse(Data(json.utf8))
    }

    private func problems(_ json: String) -> [String] {
        guard case .failure(let errors) = parse(json) else { return [] }
        return errors.problems
    }

    // MARK: - 解析

    @Test("一条处理器照 Claude Code 的写法:server、tool、input;type 可写可不写")
    func parsesRules() throws {
        let config = try #require(try parse(#"""
            {"hooks": {"tools/pre-execute": [
                {"type": "mcp_tool", "server": "guard", "tool": "check_action",
                 "input": {"tool": "${call.name}", "arguments": "${call.arguments}", "step": "${step}"}}
            ]}}
            """#).get())
        let rule = try #require(config.rules.first)
        #expect(rule.event == CallWillExecute.name)
        #expect(rule.server == "guard")
        #expect(rule.tool == "check_action")
        #expect(rule.input == .object(["tool": .string("${call.name}"), "arguments": .string("${call.arguments}"),
                                      "step": .string("${step}")]))
        #expect(rule.timeout == .seconds(10))
        #expect(rule.blockOnFailure == false)
        #expect(rule.hookName == "MCP:guard/check_action")
        #expect(config.servers == ["guard"])
    }

    @Test("timeout 是秒(可以是小数);onFailure 写 block 才在失败时拦;同一个事件上几条规则按先后")
    func defaultsAndOptions() throws {
        let config = try #require(try parse(#"""
            {"hooks": {"agent/pre-step": [
                {"server": "a", "tool": "one", "timeout": 2.5, "onFailure": "block"},
                {"server": "b", "tool": "two", "onFailure": "continue"},
                {"server": "b", "tool": "cap", "timeout": 60}
            ]}}
            """#).get())
        #expect(config.rules.map(\.hookName) == ["MCP:a/one", "MCP:b/two", "MCP:b/cap"])
        #expect(config.rules[0].timeout == .milliseconds(2500))
        // 上限 60 秒:会话层给每次调用的时限就是它(再长的写在规则里是错,见 rejects)
        #expect(config.rules[2].timeout == .seconds(60))
        #expect(config.rules.map(\.blockOnFailure) == [true, false, false])
    }

    @Test("没有文件内容、空对象、只有空的 hooks:没有规则")
    func empty() throws {
        #expect(try parse("{}").get().isEmpty)
        #expect(try parse(#"{"hooks": {}}"#).get().isEmpty)
        #expect(try parse(#"{"hooks": {"tools/pre-execute": []}}"#).get().isEmpty)
    }

    @Test("认不得的字段、事件名、写法的值都算错;一个文件里的错一次报全")
    func rejects() {
        #expect(problems("不是 JSON") == ["不是合法的 JSON"])
        #expect(problems("[]") == ["最外层要是一个对象 {…}"])
        #expect(problems(#"{"hooks": [], "extra": 1}"#).count == 2)
        let all = problems(#"""
            {"hooks": {
              "PreToolUse": [{"server": "a", "tool": "b"}],
              "tools/pre-execute": {"server": "a", "tool": "b"},
              "agent/assistant-stream-chunk": [
                {"server": "a", "tool": "b", "mcp_server": "x"},
                {"server": "a", "tool": "b", "type": "http"},
                {"server": "", "tool": "b"},
                {"server": "a"},
                {"server": "a", "tool": "b", "input": [1]},
                {"server": "a", "tool": "c", "timeout": 0},
                {"server": "a", "tool": "d", "timeout": "5"},
                {"server": "a", "tool": "e", "timeout": 61},
                {"server": "a", "tool": "f", "onFailure": "maybe"},
                {"server": "a", "tool": "g"},
                {"server": "a", "tool": "g"}
              ]
            }}
            """#)
        #expect(all.count == 12)
        #expect(all.contains { $0.contains("认不得的事件「PreToolUse」") })
        #expect(all.contains { $0.contains("hooks.tools/pre-execute 要是数组") })
        #expect(all.contains { $0.contains("有认不得的字段「mcp_server」") })
        #expect(all.contains { $0.contains(#"type 只认 "mcp_tool""#) })
        #expect(all.contains { $0.contains("缺 server") })
        #expect(all.contains { $0.contains("缺 tool") })
        #expect(all.contains { $0.contains("input 要是对象") })
        #expect(all.contains { $0.contains("timeout 要是正数(秒),最大 60") })
        #expect(all.contains { $0.contains(#"onFailure 只认 "continue" 或 "block""#) })
        #expect(all.contains { $0.contains("hooks.agent/assistant-stream-chunk[10] 与同一事件上的另一条重复了(a/g)") })
    }

    // MARK: - 跑命令的规则(ADR-0028 第 15 节)

    @Test("跑命令的规则:command 带一条命令,type 写 command 才认;不占 server 清单")
    func parsesCommandRules() throws {
        let config = try #require(try parse(#"""
            {"hooks": {"agent/pre-compaction": [
                {"type": "command", "command": "vela-hook guard", "timeout": 2.5, "onFailure": "block"}
            ]}}
            """#).get())
        let rule = try #require(config.rules.first)
        #expect(rule.event == CompactionWillRun.name)
        #expect(rule.hookName == "命令:vela-hook guard")
        #expect(rule.timeout == .milliseconds(2500))
        #expect(rule.blockOnFailure == true)
        #expect(config.servers.isEmpty)
    }

    @Test("命令与 MCP 的规则混着写,按写的先后;省了 type 与时限的也认")
    func mixesKinds() throws {
        let config = try #require(try parse(#"""
            {"hooks": {"tools/pre-execute": [
                {"command": "vela-hook start"},
                {"server": "guard", "tool": "check_action"}
            ]}}
            """#).get())
        #expect(config.rules.map(\.hookName) == ["命令:vela-hook start", "MCP:guard/check_action"])
        #expect(config.rules.map(\.timeout) == [HookWire.defaultTimeout, HookWire.defaultTimeout])
        #expect(config.servers == ["guard"])
    }

    @Test("命令规则写法错了也报出来:缺 command、空白 command、带 server、type 写 mcp_tool、两条同命令重复")
    func rejectsCommandRules() {
        let all = problems(#"""
            {"hooks": {"agent/pre-step": [
                {"type": "command"},
                {"command": "  "},
                {"command": "vela-hook", "server": "guard"},
                {"command": "vela-hook", "type": "mcp_tool"},
                {"command": "vela-hook"},
                {"command": "vela-hook"}
            ]}}
            """#)
        #expect(all.count == 5)
        #expect(all.contains { $0.contains("hooks.agent/pre-step[0] 缺 command") })
        #expect(all.contains { $0.contains("hooks.agent/pre-step[1] 缺 command") })
        #expect(all.contains { $0.contains("有认不得的字段「server」(只认 type、command、timeout、onFailure)") })
        #expect(all.contains { $0.contains(#"hooks.agent/pre-step[3] 的 type 只认 "command""#) })
        #expect(all.contains { $0.contains("hooks.agent/pre-step[5] 与同一事件上的另一条重复了(vela-hook)") })
    }

    @Test("命令规则写成文件、读回来是同一份;可省的(默认时限、不拦)不写")
    func commandFileRoundtrip() throws {
        let config = HookConfig(rules: [
            HookRule(event: CompactionWillRun.name, action: .command("vela-hook guard"),
                     timeout: .milliseconds(2500), blockOnFailure: true),
            HookRule(event: CompactionWillRun.name, action: .command("vela-hook start"),
                     timeout: HookWire.defaultTimeout, blockOnFailure: false),
        ])
        let written = String(decoding: try HookConfig.fileData(config), as: UTF8.self)
        #expect(HookConfig.parse(Data(written.utf8)) == .success(config))
        #expect(written.contains("vela-hook guard"))
        // 只有时限到了上限的那条写了 timeout;只有拦下的那条写了 onFailure
        #expect(written.components(separatedBy: "timeout").count == 2)
        #expect(written.components(separatedBy: "onFailure").count == 2)
    }

    // MARK: - 读文件

    private func loader(in dir: URL, userID: uid_t = getuid()) -> HookConfigLoader {
        HookConfigLoader(url: dir.appendingPathComponent("hooks.json"), userID: userID)
    }

    @Test("文件不在就没有规则;写上了就有了;内容没变不换代,变了才换")
    func loads() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let loader = loader(in: dir)
        let missing = loader.reload()
        #expect(missing.origin == .none && missing.config.isEmpty)
        try write(#"{"hooks": {"agent/assistant-stream-chunk": [{"server": "a", "tool": "b"}]}}"#, to: loader.url)
        let first = loader.reload()
        #expect(first.origin == .file && first.config.rules.count == 1)
        #expect(loader.reload().generation == first.generation)
        try write(#"{"hooks": {"agent/assistant-stream-chunk": [{"server": "a", "tool": "b"}, {"server": "a", "tool": "c"}]}}"#, to: loader.url)
        let changed = loader.reload()
        #expect(changed.generation == first.generation + 1)
        #expect(changed.config.rules.count == 2)
        // 删掉再写回同一份:也算换了一版
        try FileManager.default.removeItem(at: loader.url)
        #expect(loader.reload().config.isEmpty)
        try write(#"{"hooks": {"agent/assistant-stream-chunk": [{"server": "a", "tool": "b"}, {"server": "a", "tool": "c"}]}}"#, to: loader.url)
        #expect(loader.reload().generation == changed.generation + 2)
    }

    @Test("文件坏了:沿用上一份有效的,问题带上文件名;同一份坏文件不换代")
    func keepsPrevious() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let loader = loader(in: dir)
        try write(#"{"hooks": {"agent/assistant-stream-chunk": [{"server": "a", "tool": "b"}]}}"#, to: loader.url)
        let good = loader.reload()
        try write(#"{"hooks": {"nope": []}}"#, to: loader.url)
        let bad = loader.reload()
        #expect(bad.origin == .previous)
        #expect(bad.config == good.config)
        #expect(bad.problems == ["hooks.json:hooks 里有认不得的事件「nope」(能挂:\(HookWire.eventNames.joined(separator: "、")))"])
        #expect(bad.generation == good.generation)
        #expect(loader.reload().generation == good.generation)
    }

    @Test("太大的文件不采用;括号嵌套很深的按不是合法的 JSON 报出来,不崩(评审时实测过:64 KiB 内最深三万多层也一样)")
    func rejectsHuge() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let loader = loader(in: dir)
        try write(String(repeating: " ", count: 64 * 1024 + 1), to: loader.url)
        let big = loader.reload()
        #expect(big.origin == .previous && big.config.isEmpty)
        #expect(big.problems == ["hooks.json 超过 64 KiB,不采用"])
        // 没超大小,但括号嵌套到上限(没配对的、配了对的各试一次)
        for deep in [String(repeating: "[", count: 60_000), String(repeating: "[", count: 32_700) + String(repeating: "]", count: 32_700)] {
            try write(deep, to: loader.url)
            let load = loader.reload()
            #expect(load.origin == .previous && load.config.isEmpty)
            #expect(load.problems == ["hooks.json:不是合法的 JSON"])
        }
    }

    @Test("不是自己的文件不采用")
    func foreignOwner() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hooks.json")
        try write(#"{"hooks": {}}"#, to: url)
        // 属主要求成 root(这个测试进程不是 root):按「不是自己的文件」处理
        let load = HookConfigLoader(url: url, userID: 0).reload()
        #expect(load.origin == .previous)
        #expect(load.problems == ["hooks.json 的属主不是当前用户,不采用"])
        #expect(load.config.isEmpty)
    }

    // MARK: - 代入

    @Test("整串就是一个占位符:取到的值原样放进去(对象、数组也是);夹在文字里的转成 JSON 文本接上")
    func substitutes() throws {
        let input = CallWillExecute(step: 3, index: 0, call: ToolCall(id: "c", name: "click", arguments: .object(["ref": .string("e3")])))
            .hookInput
        let filled = try HookInput.fill(.object([
            "tool": .string("${call.name}"), "arguments": .string("${call.arguments}"), "step": .string("${step}"),
            "said": .string("第 ${step} 步点 ${call.arguments.ref}"), "kept": .bool(true), "many": .array([.string("${index}")]),
            "brace": .string("${"),
        ]), from: input)
        #expect(filled == .object([
            "tool": .string("click"),
            "arguments": .object(["ref": .string("e3")]),
            "step": .number(3),
            "said": .string("第 3 步点 e3"),
            "kept": .bool(true),
            "many": .array([.number(0)]),
            // 没有闭合括号的照原样留着
            "brace": .string("${"),
        ]))
    }

    @Test("取不到的抛错并说明是哪个路径:载荷里没有、下标越界、往下钻的不是对象或数组、空路径")
    func missing() {
        let input = PlanCalls(step: 1, calls: [ToolCall(id: "a", name: "look")]).hookInput
        // 取得到的对照:数组按 下标
        let found = try? HookInput.fill(.object(["a": .string("${calls.0.name}")]), from: input)
        #expect(found == .object(["a": .string("look")]))
        for path in ["calls.5.name", "step.next", "nope", "", "a..b"] {
            let result = Result { try HookInput.fill(.object(["a": .string("${\(path)}")]), from: input) }
            guard case .failure(let error) = result, let missing = error as? HookInput.Missing else {
                Issue.record("「\(path)」该取不到")
                continue
            }
            #expect(missing.path == path)
            #expect(missing.description == "载荷里没有「\(path)」")
        }
    }
}

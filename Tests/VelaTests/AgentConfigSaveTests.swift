import AgentCore
import Darwin
import Foundation
import MCPServer
import SessionCore
import Testing
@testable import Vela

/// 设置页保存 MCP server 的定义与钩子规则(ADR-0038):写出来的文件文本,与「校验、写文件、立刻重读」的保存路径
@Suite("AgentConfigSave", .timeLimit(.minutes(1)))
struct AgentConfigSaveTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-agent-config-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func permissions(of url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    // MARK: - mcp.json

    private var local: MCPServerConfig {
        MCPServerConfig(name: "files", transport: .stdio(command: "npx", args: ["-y", "server", "~/Notes"], env: ["KEY": "值"]))
    }

    private var remote: MCPServerConfig {
        MCPServerConfig(name: "github",
                        transport: .http(url: URL(string: "https://api.githubcopilot.com/mcp/")!,
                                        headers: ["Authorization": "Bearer ${GITHUB_TOKEN}"]))
    }

    /// 命令是空的:解析不收
    private var broken: MCPServerConfig {
        MCPServerConfig(name: "x", transport: .stdio(command: "", args: [], env: [:]))
    }

    @Test("mcp.json 的文件文本读回来是同一份;可省的(默认的启动等待、空的参数与环境变量、空的请求头)不写")
    func mcpFileText() throws {
        let slow = MCPServerConfig(name: "slow", transport: .stdio(command: "uvx", args: [], env: [:]), startupSeconds: 90)
        let config = MCPConfig(servers: [local, remote, slow])
        let written = text(try MCPConfig.fileData(config))
        guard case .success(let parsed) = MCPConfig.parse(Data(written.utf8)) else {
            Issue.record("写出来的文本读不回来")
            return
        }
        #expect(parsed == config)
        // 默认的 30 秒不写,写了的 90 秒写
        #expect(written.components(separatedBy: "startupSeconds").count == 2)
        // slow 没有 args、env:这两个键只出现 files 那一次
        #expect(written.components(separatedBy: #""args""#).count == 2)
        #expect(written.components(separatedBy: #""env""#).count == 2)
        #expect(written.components(separatedBy: #""headers""#).count == 2)
        #expect(MCPConfig.fileProblems(config).isEmpty)

        let empty = text(try MCPConfig.fileData(.empty))
        #expect(empty.contains(#""servers""#))
        #expect(MCPConfig.parse(Data(empty.utf8)) == .success(.empty))
    }

    @Test("写成文件、读回来有问题就在这里报:与解析同一套话")
    func mcpFileProblems() {
        let problems = MCPConfig.fileProblems(MCPConfig(servers: [broken]))
        #expect(problems == ["servers[0](x) 的 command 要是非空的命令(如 npx、uvx 或程序的完整路径)"])
        #expect(MCPConfig.problems(in: Data("{\"servers\": \"nope\"}".utf8)) == ["servers 要是数组 […]"])
    }

    @Test("保存:写成只有自己能读写的文件,重读是同一份;校验不过的不写,文件不动")
    func mcpLoaderSaves() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp.json")
        let loader = MCPConfigLoader(url: url)
        let config = MCPConfig(servers: [local, remote])
        try loader.save(config)
        let written = try Data(contentsOf: url)
        #expect(try permissions(of: url) == 0o600)
        let load = loader.reload()
        #expect(load.origin == .file && load.config == config)
        // 临时文件改名成它,目录里不留尾巴
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["mcp.json"])

        let refused = ConfigFileSaveError.refused(MCPConfig.fileProblems(MCPConfig(servers: [broken])))
        #expect(throws: refused) { try loader.save(MCPConfig(servers: [broken])) }
        #expect(try Data(contentsOf: url) == written)
        #expect(loader.current == config)
    }

    @Test("符号链接:写到它指向的文件,链接自己留着")
    func mcpSavesThroughSymlink() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dotfiles = dir.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let real = dotfiles.appendingPathComponent("mcp.json")
        try RegularFile.write(try MCPConfig.fileData(.empty), to: real)
        let link = dir.appendingPathComponent("mcp.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let config = MCPConfig(servers: [local])
        try MCPConfigLoader(url: link).save(config)
        let kind = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        #expect(kind == .typeSymbolicLink)
        #expect(MCPConfig.parse(try Data(contentsOf: real)) == .success(config))
        #expect(try permissions(of: real) == 0o600)
        #expect(MCPConfigLoader(url: link).reload().origin == .file)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dotfiles.path) == ["mcp.json"])
    }

    @Test("MCP 这一路的保存:写进去、断开重连之后读回来的就是新的一份;写不成带回原因,文件不动")
    func mcpMountingSaves() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp.json")
        let mounting = MCPMounting(configURL: url) { _ in }
        let config = MCPConfig(servers: [local])
        guard case .success(let load) = await mounting.save(config) else {
            Issue.record("合格的没存上")
            return
        }
        #expect(load.origin == .file && load.config == config)
        let shown = mounting.load()
        #expect(shown.origin == .file && shown.config == config)
        #expect(try permissions(of: url) == 0o600)

        guard case .failure(let error) = await mounting.save(MCPConfig(servers: [broken])) else {
            Issue.record("不合格的居然存上了")
            return
        }
        #expect(error.texts == MCPConfig.fileProblems(MCPConfig(servers: [broken])))
        #expect(MCPConfig.parse(try Data(contentsOf: url)) == .success(config))
    }

    // MARK: - hooks.json

    private func rule(_ event: String, _ server: String, _ tool: String, input: JSONValue? = nil,
                      timeout: Duration = HookWire.defaultTimeout, block: Bool = false) -> HookRule {
        HookRule(event: event, action: .mcpTool(server: server, tool: tool, input: input),
                 timeout: timeout, blockOnFailure: block)
    }

    @Test("hooks.json 的文件文本读回来是同一份;同一个事件上的先后照旧;可省的(默认时限、不拦)不写")
    func hookFileText() throws {
        let events = HookWire.eventNames.sorted()
        let first = events[0], second = events[1]
        let config = HookConfig(rules: [
            rule(first, "lint", "check", input: .object(["path": .string("${call.arguments.path}")]), timeout: .seconds(3), block: true),
            rule(first, "lint", "format"),
            rule(second, "notes", "append", input: .object(["text": .string("done")]), timeout: .milliseconds(2500)),
        ])
        let written = text(try HookConfig.fileData(config))
        guard case .success(let parsed) = HookConfig.parse(Data(written.utf8)) else {
            Issue.record("写出来的文本读不回来")
            return
        }
        #expect(parsed == config)
        #expect(parsed.rules.map(\.tool) == ["check", "format", "append"])
        #expect(written.components(separatedBy: "timeout").count == 3)
        #expect(written.components(separatedBy: "onFailure").count == 2)
        #expect(written.components(separatedBy: #""input""#).count == 3)
        #expect(HookConfig.fileProblems(config).isEmpty)

        let empty = text(try HookConfig.fileData(.empty))
        #expect(HookConfig.parse(Data(empty.utf8)) == .success(.empty))
    }

    @Test("写成文件、读回来有问题就在这里报:与解析同一套话")
    func hookFileProblems() {
        let unknown = HookConfig(rules: [rule("no/such-event", "lint", "check")])
        #expect(HookConfig.fileProblems(unknown).contains { $0.hasPrefix("hooks 里有认不得的事件「no/such-event」") })

        let event = HookWire.eventNames[0]
        let duplicated = HookConfig(rules: [rule(event, "lint", "check"), rule(event, "lint", "check")])
        #expect(HookConfig.fileProblems(duplicated) == ["hooks.\(event)[1] 与同一事件上的另一条重复了(lint/check)"])
    }

    @Test("保存:写成只有自己能读写的文件,重读是同一份;校验不过的不写,文件不动")
    func hookLoaderSaves() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hooks.json")
        let loader = HookConfigLoader(url: url)
        let config = HookConfig(rules: [rule(HookWire.eventNames[0], "lint", "check")])
        try loader.save(config)
        let written = try Data(contentsOf: url)
        #expect(try permissions(of: url) == 0o600)
        let load = loader.reload()
        #expect(load.origin == .file && load.config == config)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["hooks.json"])

        let bad = HookConfig(rules: [rule("no/such-event", "lint", "check")])
        #expect(throws: ConfigFileSaveError.refused(HookConfig.fileProblems(bad))) { try loader.save(bad) }
        #expect(try Data(contentsOf: url) == written)
        #expect(loader.reload().config == config)
    }

    @Test("钩子这一路的保存:写进去、重读之后读回来的就是新的一份;写不成带回原因,文件不动")
    func hookMountingSaves() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hooks.json")
        let mounting = HookMounting(configURL: url, client: MCPClient(onProblem: { _ in }), mcpConfig: { .empty }, announce: { _ in })
        let config = HookConfig(rules: [rule(HookWire.eventNames[0], "lint", "check")])
        guard case .success(let load) = mounting.save(config) else {
            Issue.record("合格的没存上")
            return
        }
        #expect(load.origin == .file && load.config == config)
        let shown = mounting.load()
        #expect(shown.origin == .file && shown.config == config)
        #expect(try permissions(of: url) == 0o600)

        let bad = HookConfig(rules: [rule("no/such-event", "lint", "check")])
        guard case .failure(let error) = mounting.save(bad) else {
            Issue.record("不合格的居然存上了")
            return
        }
        #expect(error.texts == HookConfig.fileProblems(bad))
        #expect(HookConfig.parse(try Data(contentsOf: url)) == .success(config))
    }

    // MARK: - 弹窗里的草稿

    @Test("钩子规则的草稿:时限原样显示、原样读回(0.25 秒不会留成 0.2);不是数、出界的边填边报")
    func ruleDraftKeepsTimeout() {
        let event = HookWire.eventNames[0]
        func shown(_ timeout: Duration) -> String { HookRuleDraft(existing: rule(event, "lint", "check", timeout: timeout)).timeout }
        let quarter = HookRuleDraft(existing: rule(event, "lint", "check", timeout: .milliseconds(250)))
        #expect(shown(.milliseconds(250)) == "0.25" && quarter.rule.timeout == .milliseconds(250))
        #expect(shown(.milliseconds(1050)) == "1.05" && shown(.milliseconds(2500)) == "2.5" && shown(.seconds(3)) == "3")
        #expect(shown(HookWire.defaultTimeout).isEmpty && shown(HookRule.maxTimeout) == "60")

        var typed = HookRuleDraft(existing: nil)
        typed.event = event
        typed.server = "lint"
        typed.tool = "check"
        typed.input = "不是 JSON"
        #expect(typed.localProblems == ["参数要是一个 JSON 对象({…})"])
        typed.input = ""
        for bad in ["0", "-1", "60.5", "abc", "inf"] {
            typed.timeout = bad
            #expect(typed.localProblems == ["时限要是正数(秒),最多 60"])
            #expect(typed.rule.timeout == HookWire.defaultTimeout)
        }
        typed.timeout = "60"
        #expect(typed.localProblems.isEmpty && typed.rule.timeout == HookRule.maxTimeout)
        typed.timeout = " 0.5 "
        #expect(typed.rule.timeout == .milliseconds(500))
    }

    @Test("跑命令规则的草稿:落成规则、填回表单还是同一条;空白的命令由整份校验按「缺 command」报")
    func commandRuleDraft() {
        var typed = HookRuleDraft(existing: nil)
        typed.runsCommand = true
        typed.event = HookWire.eventNames[1]
        typed.command = " vela-hook guard "
        typed.timeout = "2.5"
        typed.blocks = true
        typed.input = "不是 JSON"
        // 跑命令的那种没有参数可写,参数的错不在这里报
        #expect(typed.localProblems.isEmpty)
        let written = typed.rule
        #expect(written.hookName == "命令:vela-hook guard" && written.timeout == .milliseconds(2500) && written.blockOnFailure)
        let read = HookRuleDraft(existing: written)
        #expect(read.runsCommand && read.command == "vela-hook guard" && read.timeout == "2.5" && read.blocks)
        #expect(read.rule == written)

        // MCP 的那条照旧:不是跑命令的
        let mcp = HookRuleDraft(existing: rule(HookWire.eventNames[2], "lint", "check"))
        #expect(!mcp.runsCommand && mcp.rule == rule(HookWire.eventNames[2], "lint", "check"))

        // 空白的命令写不成文件,保存前由读的那一套报出来
        var blank = HookRuleDraft(existing: nil)
        blank.runsCommand = true
        #expect(HookConfig.fileProblems(HookConfig(rules: [blank.rule])).contains { $0.contains("缺 command") })
    }

    @Test("编辑已有规则:身份(事件、类型、server、工具、命令)以原规则为准,改了也落回原来那一条;参数、时限、拦不拦照改")
    func editingLocksIdentity() {
        // 命令那条:弹窗里身份的格子都禁用了;这里装作用户改到了,落回去的也还是原来那一条,不会多出一条
        let original = HookRule(event: HookWire.eventNames[1], action: .command("vela-hook guard"),
                                timeout: .seconds(5), blockOnFailure: false)
        var draft = HookRuleDraft(existing: original)
        draft.command = "vela-hook hacked"
        draft.event = HookWire.eventNames[2]
        draft.timeout = "2.5"
        draft.blocks = true
        let amended = draft.amended(existing: original)
        #expect(amended.identity == original.identity)
        #expect(amended.command == "vela-hook guard")
        #expect(amended.timeout == .milliseconds(2500) && amended.blockOnFailure)

        // MCP 的那条:server、工具锁住,参数(不禁用)照草稿的
        let mcpOriginal = rule(HookWire.eventNames[3], "lint", "check", input: .object(["a": .string("1")]))
        var mcpDraft = HookRuleDraft(existing: mcpOriginal)
        mcpDraft.server = "other"
        mcpDraft.tool = "else"
        mcpDraft.input = #"{"a": "2"}"#
        let mcpAmended = mcpDraft.amended(existing: mcpOriginal)
        #expect(mcpAmended.identity == mcpOriginal.identity)
        #expect(mcpAmended.server == "lint" && mcpAmended.tool == "check")
        #expect(mcpAmended.input == .object(["a": .string("2")]))
    }

    @Test("MCP server 的草稿:环境变量与请求头切在第一个分隔符上,值里的 = 或 : 留在值里;定义填回表单再存还是同一个")
    func serverDraftSplitsPairs() {
        var draft = MCPServerDraft()
        draft.name = " files "
        draft.command = " npx "
        draft.args = " -y \n\n server ~/Notes "
        draft.env = "A=b=c\nTOKEN=${TOKEN}"
        draft.startup = " 90 "
        guard case .stdio(let command, let args, let env) = draft.server.transport else {
            Issue.record("不是本地命令")
            return
        }
        // 两边的空白去掉,空的行不要
        #expect(command == "npx" && args == ["-y", "server ~/Notes"] && env == ["A": "b=c", "TOKEN": "${TOKEN}"])
        #expect(draft.server.name == "files" && draft.server.startupSeconds == 90 && draft.localProblems.isEmpty)
        let local = MCPServerDraft(existing: draft.server)
        #expect(local.server == draft.server && local.args == "-y\nserver ~/Notes" && local.startup == "90")

        draft.kind = .remote
        draft.url = " https://example.com/mcp "
        draft.headers = "Authorization: Bearer t=1\nX-Empty:\nx=y: z"
        guard case .http(let url, let headers) = draft.server.transport else {
            Issue.record("不是远程地址")
            return
        }
        #expect(url.absoluteString == "https://example.com/mcp")
        #expect(headers == ["Authorization": "Bearer t=1", "X-Empty": "", "x": "y: z"])
        #expect(draft.localProblems.isEmpty)
        #expect(MCPServerDraft(existing: draft.server).server == draft.server)

        // 没有分隔符的行边填边报
        draft.headers = "Authorization: Bearer t=1\n坏的一行"
        #expect(draft.localProblems == ["请求头要写成 名字: 值,一行一个(没有冒号的:坏的一行)"])
    }
}

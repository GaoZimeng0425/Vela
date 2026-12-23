import AgentCore
import Darwin
import Foundation
import MCPServer
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 组装根里 MCP 与 skill 这两路的接线:mcp.json 的读取、每件 agent 的工具目录、问题怎么报(ADR-0016 第 3 条、ADR-0018)
@Suite("MCPMounting", .timeLimit(.minutes(1)))
struct MCPMountingTests {
    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 写一个权限是 600 的配置文件(含密钥的文件只认这个权限)
    private func write(_ text: String, to url: URL, mode: mode_t = 0o600) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func profile(servers: [String] = [], skills: [String] = []) -> AgentProfile {
        AgentProfile(id: "tester", summary: "测试用", systemPrompt: "你是测试", skillNames: skills, mcpServers: servers)
    }

    /// 记下提示(有的来自别的任务)
    private final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func add(_ text: String) { lock.withLock { entries.append(text) } }
        var all: [String] { lock.withLock { entries } }
    }

    /// 假的内建工具目录:记下开工与调用
    private final class LocalTools: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec] = [ToolSpec(name: "look", description: "看一眼", parameters: []),
                                 ToolSpec(name: "shared", description: "内建的那个", parameters: [])]
        private let lock = NSLock()
        private var prepared = 0
        private(set) var executed: [String] = []
        var prepareCount: Int { lock.withLock { prepared } }
        func prepare() async { lock.withLock { prepared += 1 } }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { executed.append(call.name) }
            return .success("内建:\(call.name)")
        }
    }

    // MARK: - 模型 key 交给点了名的 server

    @Test("mcp.json 里写了 ${变量} 的 server 拿得到点了名才给的变量,没写的拿不到")
    func handsNamedVariablesToServersThatAsk() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 不是真的 MCP server:把拿到的变量写进文件就退出,握手必然不成,这里只看写下了什么
        func entry(_ name: String, env: String) -> String {
            let file = directory.appendingPathComponent(name).path
            return #"{"name":"\#(name)","command":"/bin/sh","args":["-c","printf %s \"[$MODEL_KEY]\" > '\#(file)'"],"env":{\#(env)}}"#
        }
        let url = directory.appendingPathComponent("mcp.json")
        try write(#"{"servers":[\#(entry("asks", env: #""MODEL_KEY":"${MODEL_KEY}""#)),\#(entry("silent", env: ""))]}"#, to: url)
        let mounting = MCPMounting(configURL: url, namedVariables: ["MODEL_KEY": "k0"], notice: { _ in })

        await mounting.client.tools(servers: ["asks", "silent"], config: { mounting.loadConfig() }).prepare()
        await mounting.client.shutdown()

        func written(_ name: String) -> String? {
            try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        }
        #expect(written("asks") == "[k0]")
        #expect(written("silent") == "[]")
    }

    // MARK: - mcp.json 的读取

    @Test("mcp.json 不在:没有 server;写了合法的就采用;改了再读就是新的")
    func loadsFile() throws {
        let url = try tempDirectory().appendingPathComponent("mcp.json")
        let loader = MCPConfigLoader(url: url)
        let missing = loader.reload()
        #expect(missing.origin == .none)
        #expect(missing.config == .empty)

        try write(#"{"servers":[{"name":"lab","command":"/bin/echo"}]}"#, to: url)
        let loaded = loader.reload()
        #expect(loaded.origin == .file)
        #expect(loaded.config.servers.map(\.name) == ["lab"])
        #expect(loader.current.servers.map(\.name) == ["lab"])
    }

    @Test("mcp.json 有错:整份不采用,沿用上一份有效的;问题带着文件名,一次报全;修好了就恢复")
    func keepsLastValid() throws {
        let url = try tempDirectory().appendingPathComponent("mcp.json")
        let loader = MCPConfigLoader(url: url)
        try write(#"{"servers":[{"name":"lab","command":"/bin/echo"}]}"#, to: url)
        _ = loader.reload()

        try write(#"{"servers":[{"name":"lab"},{"colour":"red"}]}"#, to: url)
        let broken = loader.reload()
        #expect(broken.origin == .previous)
        #expect(broken.config.servers.map(\.name) == ["lab"])
        #expect(broken.problems.count >= 2)
        #expect(broken.problems.allSatisfy { $0.hasPrefix("mcp.json:") })

        try write("{", to: url)
        #expect(loader.reload().origin == .previous)
        #expect(loader.current.servers.map(\.name) == ["lab"])

        try write(#"{"servers":[]}"#, to: url)
        #expect(loader.reload().origin == .file)
        #expect(loader.current == .empty)
    }

    @Test("mcp.json 里有密钥:权限不是只有自己能读写、属主不是自己、太大、不是普通文件——都不读,沿用上一份并说清怎么改")
    func refusesUnsafeFile() throws {
        let directory = try tempDirectory()
        let url = directory.appendingPathComponent("mcp.json")
        let loader = MCPConfigLoader(url: url)
        try write(#"{"servers":[{"name":"lab","command":"/bin/echo"}]}"#, to: url)
        _ = loader.reload()

        try write("{}", to: url, mode: 0o644)
        let lax = loader.reload()
        #expect(lax.origin == .previous)
        #expect(lax.problems == ["mcp.json 的权限是 644,里面可能有密钥,要改成只有自己能读写:chmod 600 \(url.path)"])
        #expect(lax.config.servers.map(\.name) == ["lab"])

        try write("{}", to: url, mode: 0o600)
        #expect(MCPConfigLoader(url: url, userID: getuid() + 1).reload().problems
                == ["mcp.json 的属主不是当前用户,里面可能有密钥,不采用"])

        try write(String(repeating: " ", count: MCPConfigLoader.maxBytes + 1), to: url)
        #expect(loader.reload().problems == ["mcp.json 超过 \(MCPConfigLoader.maxBytes / 1024) KiB,不采用"])

        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(loader.reload().problems == ["mcp.json 不是普通文件,不采用"])
    }

    // MARK: - 每件 agent 的工具目录

    private struct Marked: ToolExecuting {
        let inner: any ToolExecuting
        var specs: [ToolSpec] { inner.specs + [ToolSpec(name: "marked", description: "", parameters: [])] }
        func execute(_ call: ToolCall) async throws -> ToolResult { try await inner.execute(call) }
    }

    @Test("装配根要套在 MCP 工具外面的那层(引用换真值)真的套上了,只套 MCP 那一份")
    func wrapsMountedTools() throws {
        let mounting = MCPMounting(configURL: try tempDirectory().appendingPathComponent("mcp.json"),
                                   wrapping: { Marked(inner: $0) }, notice: { _ in })
        #expect(mounting.tools(for: profile(servers: ["ghost"]), local: LocalTools()).specs.map(\.name) == ["look", "shared", "marked"])
        #expect(mounting.tools(for: profile(), local: LocalTools()).specs.map(\.name) == ["look", "shared"])
    }

    @Test("没挂 server 的 agent:工具目录就是内建的那份;挂了的在后面接上 MCP 工具")
    func toolsPerProfile() async throws {
        let directory = try tempDirectory()
        let notes = Notes()
        let mounting = MCPMounting(configURL: directory.appendingPathComponent("mcp.json")) { notes.add($0) }
        let local = LocalTools()

        let plain = mounting.tools(for: profile(), local: local)
        #expect(plain.specs.map(\.name) == ["look", "shared"])

        let mounted = mounting.tools(for: profile(servers: ["ghost"]), local: local)
        #expect(mounted is CombinedTools)
        await mounted.prepare()
        // mcp.json 里没有这个 server:内建的照在,这次没有 MCP 工具;报一次
        #expect(mounted.specs.map(\.name) == ["look", "shared"])
        #expect(notes.all == ["MCP server「ghost」agent 挂载了它,mcp.json 里没有这个 server"])
    }

    @Test("server 没启动好:提示带着 server 名与原因,这条任务里只有内建工具;同一件任务里不重复报")
    func reportsStartupFailure() async throws {
        let directory = try tempDirectory()
        let url = directory.appendingPathComponent("mcp.json")
        let notes = Notes()
        try write(#"{"servers":[{"name":"lab","command":"/nonexistent/lab-server"}]}"#, to: url)
        let mounting = MCPMounting(configURL: url) { notes.add($0) }
        let tools = mounting.tools(for: profile(servers: ["lab"]), local: LocalTools())

        await tools.prepare()
        #expect(tools.specs.map(\.name) == ["look", "shared"])
        #expect(notes.all.count == 1)
        #expect(notes.all.first?.hasPrefix("MCP server「lab」没启动好(找不到命令「/nonexistent/lab-server」") == true)
        // 配置文件本身没问题:不报配置的错
        #expect(notes.all.contains { $0.contains("没有采用") } == false)
    }

    @Test("mcp.json 有错:启动时合成一条提示;之后开工读到同一批问题不重复报;换了一批、或修好了再坏,重新报")
    func reportsConfigProblemsOnce() async throws {
        let url = try tempDirectory().appendingPathComponent("mcp.json")
        let notes = Notes()
        try write(#"{"colour":"red"}"#, to: url)
        let mounting = MCPMounting(configURL: url) { notes.add($0) }
        #expect(notes.all.count == 1)
        let reported = try #require(notes.all.first)
        #expect(reported.hasPrefix("mcp.json 没有采用,沿用上一份有效的定义(启动时即「没有 server」):mcp.json:"))

        // 配置还是坏的:问题没变,不再报;server 在沿用的那份(启动时即「没有」)里找不到,另报一次
        let tools = mounting.tools(for: profile(servers: ["lab"]), local: LocalTools())
        await tools.prepare()
        #expect(notes.all.count == 2)
        #expect(notes.all.last == "MCP server「lab」agent 挂载了它,mcp.json 里没有这个 server")

        try write(#"{"tint":"blue"}"#, to: url)  // 换了一个不认识的字段:问题清单变了
        await tools.prepare()
        #expect(notes.all.count == 3, "换了一批问题要重新报;实际:\(notes.all)")

        try write(#"{"servers":[]}"#, to: url)
        await tools.prepare()
        #expect(notes.all.count == 3, "修好了不报;实际:\(notes.all)")

        try write(#"{"colour":"red"}"#, to: url)
        await tools.prepare()
        #expect(notes.all.count == 4, "修好之后再坏要重新报;实际:\(notes.all)")
    }

    // MARK: - 给 agent 的问题记录

    @Test("任务收尾取问题:只取这段时间里、挂载的 server 的;同一 server 同类留最新一条;太久前的丢弃")
    func recentProblems() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mounting = MCPMounting(configURL: directory.appendingPathComponent("mcp.json")) { _ in }
        let old = MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(旧),2秒后再试")
        mounting.record(old, at: Date(timeIntervalSinceNow: -3_600))
        mounting.record(MCPProblem(server: "other", kind: .crashed, message: "进程退出了"), at: Date(timeIntervalSinceNow: -30))
        mounting.record(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了(头一回)"), at: Date(timeIntervalSinceNow: -20))
        mounting.record(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了(第二回)"), at: Date(timeIntervalSinceNow: -10))
        let since = Date(timeIntervalSinceNow: -60)
        let problems = mounting.problems(since: since, servers: ["lab", "other"])
        #expect(problems.map { "\($0.server):\($0.kind.rawValue)" } == ["other:crashed", "lab:crashed"])
        #expect(problems.last?.message == "进程退出了(第二回)")
        #expect(mounting.problems(since: Date(), servers: ["lab", "other"]).isEmpty)  // 只取这之后的
        #expect(mounting.problems(since: since, servers: ["ghost"]).isEmpty)  // 没挂的不带
    }

    // MARK: - 合成的工具目录

    @Test("几份目录接成一份:目录合并、重名的取前面的;开工时挨个就绪;调用交给有这个工具的那份;都没有按未知工具失败")
    func combinedTools() async throws {
        let first = LocalTools()
        let other = FixedTools(specs: [ToolSpec(name: "shared", description: "后面那份的同名工具", parameters: []),
                                        ToolSpec(name: "extra", description: "多出来的", parameters: [])])
        let combined = CombinedTools([first, other])

        #expect(combined.specs.map(\.name) == ["look", "shared", "extra"])
        #expect(combined.specs.map(\.description) == ["看一眼", "内建的那个", "多出来的"])

        await combined.prepare()
        #expect(first.prepareCount == 1)
        #expect(other.prepareCount == 1)

        #expect(try await combined.execute(ToolCall(id: "", name: "extra", arguments: .object([:]))).detail == "extra")
        // 同名的归排在前面的那份
        #expect(try await combined.execute(ToolCall(id: "", name: "shared", arguments: .object([:]))).detail == "内建:shared")
        #expect(try await combined.execute(ToolCall(id: "", name: "ghost", arguments: .object([:]))).detail == "未知工具:ghost")
    }

    /// 只回工具名与说明的假目录
    private final class FixedTools: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec]
        private let lock = NSLock()
        private var prepared = 0
        var prepareCount: Int { lock.withLock { prepared } }
        init(specs: [ToolSpec]) { self.specs = specs }
        func prepare() async { lock.withLock { prepared += 1 } }
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(call.name) }
    }

    // MARK: - skill 注入

    @Test("skill 开工时现读:引用的拼成一段进提示词;读不出的、引用了却没有的,合成提示报一次,同一批不重复报")
    func skillPrompt() async throws {
        let directory = try tempDirectory()
        let skills = directory.appendingPathComponent("skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try #"""
        ---
        name: commit-style
        description: 提交信息怎么写
        ---
        用英文写提交信息。
        """#.write(to: skills.appendingPathComponent("commit-style.md"), atomically: true, encoding: .utf8)
        try "没有 front-matter".write(to: skills.appendingPathComponent("broken.md"), atomically: true, encoding: .utf8)
        let notes = Notes()
        let mount = SkillMount(directory: skills) { notes.add($0) }

        #expect(await mount.prompt(named: []) == "")
        #expect(notes.all.isEmpty)  // 没引用就不读目录

        let prompt = await mount.prompt(named: ["commit-style"])
        #expect(prompt.contains("## skill:commit-style"))
        #expect(prompt.contains("用英文写提交信息。"))
        _ = await mount.prompt(named: ["commit-style"])
        #expect(notes.all.count == 1)
        #expect(notes.all.first?.hasPrefix("skill 没加载成:broken.md:") == true)

        // 引用了却没加载成的(目录里没有)也算一处;同一批不重复报
        let withGhost = await mount.prompt(named: ["commit-style", "ghost"])
        #expect(withGhost.contains("没加载成的 skill(ghost:目录里没有)。"))
        #expect(notes.all.count == 2)
        #expect(notes.all.last == "skill 没加载成:broken.md:开头不是 front-matter(第一行要是 ---)(另有 1 处,见日志)")
        _ = await mount.prompt(named: ["commit-style", "ghost"])
        #expect(notes.all.count == 2)
    }
}

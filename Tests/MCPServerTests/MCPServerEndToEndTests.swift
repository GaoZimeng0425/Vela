import AgentCore
import Darwin
import Foundation
import MCP
import Network
import Testing
import TestTempRoot
import TestWaits
@testable import MCPServer

// MARK: - 夹具

/// 测试用的 MCP server(Tests/Fixtures/MCPLabServer):跟测试产物一起编译出来,放在同一个目录
enum LabFixture {
    static let name = "MCPLabServer"

    static func locate(fileManager: FileManager = .default) throws -> String {
        let root = URL(fileURLWithPath: #filePath) // <仓库>/Tests/MCPServerTests/<本文件>;feat-test 读:Tests/Fixtures/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent(name),
            root.appendingPathComponent(".build/out/Products/Debug/\(name)"),
            root.appendingPathComponent(".build/debug/\(name)"),
            root.appendingPathComponent(".build/arm64-apple-macosx/debug/\(name)"),
        ].map(\.path)
        guard let found = candidates.first(where: { fileManager.isExecutableFile(atPath: $0) }) else {
            throw LabFixtureMissing(searched: candidates)
        }
        return found
    }
}

struct LabFixtureMissing: Error, CustomStringConvertible {
    let searched: [String]
    var description: String { "找不到测试用的 MCP server(\(LabFixture.name));找过:\(searched.joined(separator: "、"))" }
}

/// 进程还在不在(退出后被收走之前是僵尸,也还在)
private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

/// 等到 `condition` 成立;过了 `timeout` 还不成立返回 false
/// 这段时间里本进程用了多少 CPU(秒)。握手失败后 SDK 的消息循环要是没人收拾,空闲着也会烧满一个核
private func cpuSeconds(during seconds: Double) async -> Double {
    func used() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }
    let before = used()
    try? await Task.sleep(for: .seconds(seconds))
    return used() - before
}

/// 现在没人听的一个本机端口(取到号就放开监听)。等系统交回「监听就绪」最多 5 秒:
/// 状态回调一退化(不来)就到点报红,不再挂住
private func unusedPort(sourceLocation: SourceLocation = #_sourceLocation) async throws -> UInt16 {
    let listener = try NWListener(using: .tcp, on: .any)
    let port = await TestWaits.bounded(sourceLocation: sourceLocation) {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16, Never>) in
            listener.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                continuation.resume(returning: listener.port?.rawValue ?? 1)
                listener.cancel()
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: .global())
        }
    }
    return try #require(port)
}

/// 等到 `condition` 成立;过了 `timeout` 还不成立返回 false(到点由 TestWaits 记一条失败在调用处,不自己空转掐表)
private func waitUntil(timeout: Duration = TestWaits.standardLimit, _ condition: @Sendable () -> Bool,
                       sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
    await TestWaits.until(within: timeout, sourceLocation: sourceLocation, condition)
}

// MARK: - 一轮端到端

/// 真客户端(SDK 的连接器)+ 真的拉起一个本地 server 进程。用完 `close()`;测试中途断言失败把它丢下时,析构里照样把进程收掉
final class LabRun: Sendable {
    struct Settings {
        /// 配置里的命令;不给就是夹具本身
        var command: String?
        var startupSeconds = 10
        var callTimeout: Duration = .seconds(10)
        var idleTimeout: Duration = .seconds(600)
        /// 多给 server 进程的环境变量(LAB_START_DELAY、LAB_STDERR_LINES……)
        var environment: [String: String] = [:]
        /// 「命令 → 可执行文件」那一步;默认原样返回,不碰登录 shell
        var resolve: @Sendable (String, [String: String]) async throws -> String = { command, _ in command }

        init(command: String? = nil, startupSeconds: Int = 10, callTimeout: Duration = .seconds(10),
             idleTimeout: Duration = .seconds(600), environment: [String: String] = [:],
             resolve: @escaping @Sendable (String, [String: String]) async throws -> String = { command, _ in command }) {
            self.command = command
            self.startupSeconds = startupSeconds
            self.callTimeout = callTimeout
            self.idleTimeout = idleTimeout
            self.environment = environment
            self.resolve = resolve
        }
    }

    let directory: URL
    /// 夹具启动时把自己的进程号写在这里
    let pidFile: String
    let clock: ManualClock
    let log: ProblemLog
    let client: MCPClient
    let tools: any ToolExecuting

    init(settings: Settings = Settings()) throws {
        let executable = try settings.command ?? LabFixture.locate()
        let directory = TestTempRoot.url.appending(path: "vela-mcp-e2e-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appending(path: "lab.pid").path
        let clock = ManualClock()
        let log = ProblemLog()
        var options = MCPClient.Options()
        options.clock = clock
        options.callTimeout = settings.callTimeout
        options.idleTimeout = settings.idleTimeout
        options.workingDirectory = directory
        options.environment = {
            var environment = ProcessInfo.processInfo.environment
            environment["LAB_PID_FILE"] = pidFile
            environment["LAB_TOKEN"] = "lab-token-value"
            for (name, value) in settings.environment { environment[name] = value }
            return environment
        }
        options.resolveExecutable = settings.resolve
        options.searchPath = { $0["PATH"] ?? "" } // 测试不碰真的登录 shell
        client = MCPClient(options: options, onProblem: { [log] in log.add($0) })
        let server = MCPServerConfig(name: "lab", transport: .stdio(command: executable, args: [], env: [:]),
                                     startupSeconds: settings.startupSeconds)
        let config = MCPConfig(servers: [server])
        tools = client.tools(servers: ["lab"], config: { config })
        self.directory = directory
        self.pidFile = pidFile
        self.clock = clock
        self.log = log
    }

    /// 夹具进程的进程号(它启动时写进文件;还没写就是 nil)
    var pid: pid_t? {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return value
    }

    /// 收尾:断开(进程收掉)、删临时目录
    func close() async {
        await client.shutdown()
        try? FileManager.default.removeItem(at: directory)
    }

    deinit {
        let client = client
        let directory = directory
        Task.detached(priority: .utility) {
            await client.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

/// HTTP 模式的夹具:端口交给系统挑,从它的标准输出里读出来
final class LabHTTPServer: @unchecked Sendable {
    let process: Process
    let port: UInt16

    private init(child: Process, port: UInt16) {
        process = child
        self.port = port
    }

    static func start(executable: String, pidFile: String) async throws -> LabHTTPServer {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--http", "0"]
        process.environment = ProcessInfo.processInfo.environment
            .merging(["LAB_PID_FILE": pidFile, "LAB_TOKEN": "lab-token-value"]) { $1 }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // 拉起后只取父进程这一侧的句柄(子端的系统已经关了)
        let reading = output.fileHandleForReading
        defer { try? reading.close() }
        let port: UInt16 = try await withTimeout({
            for try await line in reading.bytes.lines where line.hasPrefix("LISTENING ") {
                if let value = UInt16(line.dropFirst("LISTENING ".count)) { return value }
            }
            throw MCPClientError.launchFailed("夹具没报端口号")
        }, within: .seconds(60))
        return LabHTTPServer(child: process, port: port)
    }

    /// 不用 `waitUntilExit()`:它靠起进程的那个线程的事件循环收退出通知,这个进程是在协作线程上起的,等不到
    func stop() async {
        guard process.isRunning else { return }
        process.terminate()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while process.isRunning, clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

// MARK: - 测试

/// 客户端的端到端:真进程、真管道、真协议(stdio),远程那一路用夹具的极简 HTTP 模式
@Suite("MCPServer:端到端", .serialized, .timeLimit(.minutes(5)))
struct MCPServerEndToEndTests {
    private let toolNames = ["mcp__lab__crash", "mcp__lab__echo", "mcp__lab__fail", "mcp__lab__hang"]

    private func call(_ name: String, _ arguments: JSONValue) -> ToolCall { ToolCall(id: "", name: name, arguments: arguments) }

    /// JSON 文本 → 参数(JSONValue 没有字面量写法)
    private func json(_ text: String) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
    }

    @Test("本地 server:开工拉起进程、取到清单,工具按 mcp__server__tool 命名;参数转过去,回包转回来")
    func stdioRoundTrip() async throws {
        let run = try LabRun()
        await run.tools.prepare()

        #expect(run.tools.specs.map(\.name) == toolNames)
        let echo = try #require(run.tools.specs.first { $0.name == "mcp__lab__echo" })
        #expect(echo.parameters.map(\.name) == ["count", "flag", "tags", "text"])
        #expect(echo.parameters.map(\.type) == ["number", "string", "string", "string"])
        #expect(echo.parameters.map(\.required) == [false, false, false, true])
        let pid = try #require(run.pid)
        #expect(alive(pid))

        let reply = try await run.tools.execute(call("mcp__lab__echo", json(#"{"text":"你好","count":2,"flag":true,"tags":"[\"a\",\"b\"]"}"#)))
        #expect(reply.ok)
        #expect(reply.detail.contains(#""arguments":{"count":2,"flag":true,"tags":["a","b"],"text":"你好"}"#))
        #expect(reply.detail.contains(#""pid":\#(pid)"#))
        #expect(reply.detail.contains(#""token":"lab-token-value""#))
        #expect(run.log.all.isEmpty)
        await run.close()
    }

    @Test("本地 server:server 报的失败按失败回喂(不是「可能已执行」),连接还在")
    func serverFailure() async throws {
        let run = try LabRun()
        await run.tools.prepare()

        let reply = try await run.tools.execute(call("mcp__lab__fail", json(#"{}"#)))
        #expect(reply == ToolResult(ok: false, detail: "lab: 不给做"))
        #expect(run.log.all.isEmpty)
        let again = try await run.tools.execute(call("mcp__lab__echo", json(#"{"text":"还在"}"#)))
        #expect(again.ok)
        await run.close()
    }

    @Test("本地 server:调用中途进程退出 → 回「可能已执行了,不要盲目重试」;报崩溃并带 stderr 最后几行;退避过去后重连的是新进程")
    func crashesMidCall() async throws {
        let run = try LabRun(settings: .init(environment: ["LAB_STDERR_LINES": "2"]))
        await run.tools.prepare()
        let first = try #require(run.pid)

        let reply = try await run.tools.execute(call("mcp__lab__crash", json(#"{}"#)))
        #expect(!reply.ok)
        #expect(reply.effect == .uncertain)
        #expect(reply.detail.contains("退出了"))
        #expect(reply.detail.contains("不要盲目重试"))

        await run.log.wait(1)
        let problem = try #require(run.log.all.first)
        #expect(problem.server == "lab")
        #expect(problem.kind == .crashed)
        #expect(problem.message == "进程退出了")
        #expect(Array(problem.stderrTail.suffix(3)) == ["lab-server: 要退出了", "second line", "third line"])
        #expect(await waitUntil { !alive(first) })

        // 退避期间:不试、不重报
        await run.tools.prepare()
        #expect(run.tools.specs.isEmpty)
        #expect(run.log.all.count == 1)

        run.clock.advance(.seconds(3))
        await run.tools.prepare()
        #expect(run.tools.specs.map(\.name) == toolNames)
        #expect(run.pid != first)
        let again = try await run.tools.execute(call("mcp__lab__echo", json(#"{"text":"新进程"}"#)))
        #expect(again.ok)
        #expect(run.log.all.count == 1)
        await run.close()
    }

    @Test("本地 server:调用等到时限 → 断开并收掉进程,回「可能已执行了」;下次开工重连")
    func callTimesOut() async throws {
        let run = try LabRun(settings: .init(callTimeout: .milliseconds(400)))
        await run.tools.prepare()
        let first = try #require(run.pid)

        let reply = try await run.tools.execute(call("mcp__lab__hang", json(#"{}"#)))
        #expect(reply.effect == .uncertain)
        #expect(reply.detail.contains("超时"))
        #expect(reply.detail.contains("不要盲目重试"))

        await run.log.wait(1)
        let problem = try #require(run.log.all.first)
        #expect(problem.kind == .timedOut)
        #expect(problem.message.contains("「hang」"))
        #expect(await waitUntil { !alive(first) })

        await run.tools.prepare()
        #expect(run.tools.specs.map(\.name) == toolNames)
        #expect(run.pid != first)
        await run.close()
    }

    @Test("本地 server:启动超过 startupSeconds 还没回话 → 报没启动好并收掉进程;退避期间不重试,过了再试、报的间隔翻倍")
    func startTimesOut() async throws {
        let run = try LabRun(settings: .init(startupSeconds: 1, environment: ["LAB_START_DELAY": "600"]))
        await run.tools.prepare() // 夹具要 600 秒才回话:回得来就是到时限走的
        #expect(run.tools.specs.isEmpty)

        await run.log.wait(1)
        let first = try #require(run.log.all.first)
        #expect(first.kind == .failedToStart)
        #expect(first.message.contains("等到时限也没回话"))
        #expect(first.message.contains("2秒后再试"))
        #expect(await waitUntil { !(run.pid.map(alive) ?? false) })

        await run.tools.prepare()
        #expect(run.tools.specs.isEmpty)
        #expect(run.log.all.count == 1)

        run.clock.advance(.seconds(3))
        await run.tools.prepare()
        await run.log.wait(2)
        #expect(run.log.all.count == 2)
        #expect(run.log.all.last?.message.contains("4秒后再试") == true)
        // 没连上的 client 要收拾掉:两回握手都没成,之后空闲着不该还在烧 CPU
        #expect(await cpuSeconds(during: 1) < 0.3)
        await run.close()
    }

    @Test("本地 server:命令找不到 → 这次没有工具,报一次没启动好(说清找过哪里),不拉进程")
    func commandNotFound() async throws {
        let run = try LabRun(settings: .init(command: "/nonexistent/lab-server",
                                             resolve: { try await LoginShellPath().resolve($0, environment: $1) }))
        await run.tools.prepare()
        #expect(run.tools.specs.isEmpty)

        await run.log.wait(1)
        let problem = try #require(run.log.all.first)
        #expect(problem.kind == .failedToStart)
        #expect(problem.message.contains("找不到命令「/nonexistent/lab-server」"))
        #expect(run.pid == nil)
        await run.close()
    }

    /// 假的登录 shell 每被问一次记一笔的次数
    private func askCount(_ file: URL) -> Int { (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").count ?? 0 }

    @Test("本地命令按名字找:问登录 shell 要 PATH,只问一次;找不到报找不到命令")
    func resolvesCommandOnPath() async throws {
        let fixture = try LabFixture.locate()
        let directory = TestTempRoot.url.appending(path: "vela-mcp-path-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 假的登录 shell:每被问一次记一笔,然后报一个只含夹具所在目录的 PATH(app 自己的 PATH 里没有它)
        let asked = directory.appending(path: "asked")
        let shell = directory.appending(path: "login-shell")
        let script = "#!/bin/sh\necho asked >> \"\(asked.path)\"\nprintf %s \"\(URL(fileURLWithPath: fixture).deletingLastPathComponent().path)\"\n"
        try script.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let environment = ["HOME": NSHomeDirectory(), "SHELL": shell.path, "PATH": "/usr/bin:/bin"]

        let path = LoginShellPath()
        await path.prewarm(environment: environment)
        #expect(askCount(asked) == 1)
        let resolved = try await path.resolve("MCPLabServer", environment: environment)
        #expect(resolved == fixture)
        #expect(askCount(asked) == 1)

        // 另一份缓存:再问一次登录 shell。没有家目录就只找这几处
        let fresh = LoginShellPath()
        await #expect(throws: MCPClientError.commandNotFound(
            "no-such-lab-server",
            searched: URL(fileURLWithPath: fixture).deletingLastPathComponent().path + ":/usr/bin:/bin"
        )) {
            _ = try await fresh.resolve("no-such-lab-server", environment: environment.filter { $0.key != "HOME" })
        }
        // 带路径的命令不问 shell:不是可执行文件就是找不到
        await #expect(throws: MCPClientError.commandNotFound("/nonexistent/lab-server", searched: "它不是可执行文件")) {
            _ = try await fresh.resolve("/nonexistent/lab-server", environment: environment)
        }
        #expect(askCount(asked) == 2)
    }

    @Test("PATH 只写在 .zshrc 里的(bun 装的命令):登录 shell 报不出来也找得到")
    func findsToolsMissingFromLoginShell() async throws {
        let home = TestTempRoot.url.appending(path: "vela-mcp-home-" + UUID().uuidString)
        let tool = home.appending(path: ".bun/bin/only-in-bun")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let environment = ["HOME": home.path, "SHELL": "/usr/bin/true", "PATH": "/usr/bin:/bin"]
        #expect(try await LoginShellPath().resolve("only-in-bun", environment: environment) == tool.path)
    }

    @Test("空闲超过时限 → 断开、进程收掉(不算出事);再用时重连")
    func reapsWhenIdle() async throws {
        let run = try LabRun(settings: .init(idleTimeout: .seconds(60)))
        await run.tools.prepare()
        let first = try #require(run.pid)

        await run.client.reapIdle()
        #expect(alive(first))

        run.clock.advance(.seconds(61))
        await run.client.reapIdle()
        #expect(await waitUntil { !alive(first) })
        #expect(run.log.all.isEmpty)

        await run.tools.prepare()
        #expect(run.tools.specs.map(\.name) == toolNames)
        #expect(run.pid != first)
        await run.close()
    }

    @Test("应用退出:shutdown 收掉全部进程")
    func shutdownStopsProcess() async throws {
        let run = try LabRun()
        await run.tools.prepare()
        let pid = try #require(run.pid)
        #expect(alive(pid))

        await run.client.shutdown()
        #expect(await waitUntil { !alive(pid) })
        await run.close()
    }

    @Test("远程 server:Streamable HTTP 连上、取清单、调用;配置里的请求头(含 ${变量})带到 server")
    func httpRoundTrip() async throws {
        let server = try await LabHTTPServer.start(executable: LabFixture.locate(),
                                                   pidFile: TestTempRoot.url.appending(path: "vela-mcp-http-" + UUID().uuidString).path)
        try await finishing { await server.stop() } body: {
            let log = ProblemLog()
            var options = MCPClient.Options()
            options.environment = { ["LAB_KEY": "secret-42"] }
            let client = MCPClient(options: options, onProblem: { log.add($0) })
            let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
            let config = MCPConfig(servers: [MCPServerConfig(
                name: "lab",
                transport: .http(url: url, headers: ["Authorization": "Bearer ${LAB_KEY}", "X-From-Vela": "yes"]),
                startupSeconds: 10)])
            let tools = client.tools(servers: ["lab"], config: { config })
            await tools.prepare()

            #expect(tools.specs.map(\.name) == toolNames)
            let reply = try await tools.execute(call("mcp__lab__echo", json(#"{"text":"远程"}"#)))
            #expect(reply.ok)
            #expect(reply.detail.contains(#""text":"远程""#))
            #expect(reply.detail.contains(#""authorization":"Bearer secret-42""#))
            #expect(reply.detail.contains(#""x-from-vela":"yes""#))
            #expect(log.all.isEmpty)
            await client.shutdown()
        }
    }

    @Test("远程 server 连不上(地址没人听):很快报没启动好,不留空转")
    func httpUnreachable() async throws {
        let port = try await unusedPort()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
        let log = ProblemLog()
        let client = MCPClient(onProblem: { log.add($0) })
        let config = MCPConfig(servers: [MCPServerConfig(name: "lab", transport: .http(url: url, headers: [:]))])
        let tools = client.tools(servers: ["lab"], config: { config })

        await tools.prepare()
        #expect(tools.specs.isEmpty)
        await log.wait(1)
        #expect(log.all.first?.kind == .failedToStart)
        #expect(await cpuSeconds(during: 1) < 0.3)
        await client.shutdown()
    }

    @Test("登录脚本卡住:最多等 5 秒就按 app 自己的 PATH 找,并把那个 shell 连它起的命令一起杀掉")
    func stuckLoginShell() async throws {
        let directory = TestTempRoot.url.appending(path: "vela-mcp-stuck-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appending(path: "shell.pid")
        let shell = directory.appending(path: "login-shell")
        try "#!/bin/sh\necho $$ > \"\(pidFile.path)\"\nsleep 600\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let environment = ["HOME": NSHomeDirectory(), "SHELL": shell.path, "PATH": "/usr/bin:/bin"]

        let started = ContinuousClock.now
        let resolved = try await LoginShellPath().resolve("ls", environment: environment)
        let waited = ContinuousClock.now - started
        #expect(resolved == "/bin/ls")
        #expect(waited >= .seconds(4)) // 那个 shell 要睡 600 秒:回得来就是没等它
        let written = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(Int32(written.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await waitUntil { !alive(pid) })
    }

    /// 跑 `body`,它怎么结束都先做完 `teardown`(出错了也收尾,再把错抛出去)
    private func finishing<T>(_ teardown: () async -> Void, body: () async throws -> T) async throws -> T {
        do {
            let value = try await body()
            await teardown()
            return value
        } catch {
            await teardown()
            throw error
        }
    }
}

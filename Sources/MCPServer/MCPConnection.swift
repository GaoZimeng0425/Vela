import AgentCore
import Foundation
import MCP
import ProcessRunner
import System

// MARK: - 一次连接

/// 连上的一个 MCP server(SDK 的 Client 包一层;测试给假的)
public protocol MCPConnection: Sendable {
    /// 全部工具(翻页取全)
    func listTools() async throws -> [MCP.Tool]
    func callTool(name: String, arguments: [String: MCP.Value]) async throws -> (content: [MCP.Tool.Content], isError: Bool?)
    /// 断开:在途的调用一律以错误结束;本地 server 的进程随之收尾
    func disconnect() async
    /// 本地 server 的 stderr 最后几行(远程的没有)
    var stderrTail: [String] { get }
    /// 对端没了(进程退出):之后在途的调用都以错误结束。这个标记是同步置上的,
    /// 会话层靠它把这类失败认成「可能已经执行了」——退出回调排到会话层之前,调用那一路可能已经先拿到了错误
    var isPeerGone: Bool { get }
}

// MARK: - 建连接

/// 按配置建一条连接(测试给假的)。`onClosed`:连接不是被 `disconnect` 关掉的,而是对端没了(进程退出)时调,只调一次
public protocol MCPConnecting: Sendable {
    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection
}

/// 用官方 SDK 建连接(ADR-0018 第 1 条):本地 server 走 StdioTransport + 自管进程,远程 server 走 SDK 自带的 Streamable HTTP 传输
struct SDKConnector: MCPConnecting {
    var clientName = "Vela"
    var clientVersion: String
    /// 环境变量(配置里的 `${变量}` 从这里取)
    var environment: @Sendable () -> [String: String]
    /// 只给点了名的变量(见 `MCPClient.Options.namedVariables`)
    var namedVariables: [String: String] = [:]
    /// 值写成 `${keychain}` 的那一格的真值(见 `MCPClient.Options.storedValue`)
    var storedValue: @Sendable (MCPServerConfig, String) throws -> String? = { _, _ in nil }
    /// 把配置里的命令解析成可执行文件的完整路径
    var resolveExecutable: @Sendable (String) async throws -> String
    /// 给本地 server 进程用的 PATH(登录 shell 的 PATH 接上 app 自己的):按名字解析出来的 npx 再去起 git 之类的命令也找得到
    var searchPath: @Sendable ([String: String]) async -> String = { _ in "" }
    var workingDirectory: URL?
    /// 远程一次请求最多多久没有数据(比一次调用的时限长一点:调用卡住了要由会话层按超时处理,那里的回喂才对)
    var requestTimeout: TimeInterval = 65
    /// 各 server 的网页登录;nil = 都不能登录
    var logins: MCPLogins?
    var tuneOAuth: @Sendable (OAuthConfiguration) -> OAuthConfiguration = { $0 }

    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
        let client = Client(name: clientName, version: clientVersion)
        let transport: any Transport
        let process: StdioServerProcess?
        let keeper = logins?.keeper(for: server)
        let authorizer = keeper.map { keeper in
            MCPLoginAuthorizer(requestTimeout: requestTimeout, header: { keeper.header() }, answer: { try await keeper.answer($0) })
        }
        switch server.transport {
        case .stdio(let command, let arguments, _):
            let executable = try await resolveExecutable(command)
            let started = StdioServerProcess()
            var inherited = environment()
            let path = await searchPath(inherited)
            if !path.isEmpty { inherited["PATH"] = path }
            // 进程退出:让 SDK 立刻结束在途的请求(不然要等到调用超时),再告诉会话层对端没了
            let variables = try server.environment(inheriting: inherited, named: namedVariables,
                                                   stored: { try storedValue(server, $0) })
            let endpoints: StdioServerProcess.Endpoints
            do {
                endpoints = try started.start(
                    command: executable, arguments: arguments, environment: variables, currentDirectory: workingDirectory,
                    onExit: { _ in
                        Task.detached { await client.disconnect() }
                        onClosed()
                    })
            } catch ProcessRunError.launchFailed(let reason) {
                throw MCPClientError.launchFailed(reason)
            }
            process = started
            // SDK 的 StdioTransport 只收现成的文件描述符:读 server 的 stdout,写 server 的 stdin
            transport = StdioTransport(input: FileDescriptor(rawValue: endpoints.output.fileDescriptor),
                                       output: FileDescriptor(rawValue: endpoints.input.fileDescriptor))
        case .http(let url, _):
            process = nil
            transport = try remoteTransport(for: server, at: url, timeout: timeout, authorizer: authorizer)
        }
        do {
            try await withTimeout({
                _ = try await MCPLoginAuthorizer.sending(by: authorizer) { try await client.connect(transport: transport) }
            }, within: timeout)
        } catch {
            // 没连上也要把 client 收拾掉(2026-12-17 实测):connect 先起消息循环再做握手,握手这一步失败或超时时没人叫停它——
            // stdio 下进程一退读循环就结束,消息循环拿着一条已经完结的流空转,烧满一个核;HTTP 下传输里等会话号的那个任务永远不收口。
            // disconnect 把在途请求以错误结束、停掉消息循环、断开传输
            authorizer?.close()
            await client.disconnect()
            await process?.stop()
            throw error
        }
        await keeper?.connected()
        return SDKConnection(client: client, transport: transport, process: process, authorizer: authorizer)
    }

    /// 远程 server 的传输。平时用与登录用的是同一套:请求头照配置写的带,重定向一律不跟——
    /// SDK 找授权服务、换令牌、续期也借这份配置发请求,同样不跟
    func remoteTransport(for server: MCPServerConfig, at url: URL, timeout: Duration, streaming: Bool = true,
                         authorizer: MCPLoginAuthorizer?) throws -> HTTPClientTransport {
        let resolved = try server.resolvedHeaders(in: environment().merging(namedVariables) { _, new in new },
                                                  stored: { try storedValue(server, $0) })
        let configuration = Self.remoteConfiguration(requestTimeout: max(requestTimeout, TimeInterval(timeout.components.seconds) + 5))
        return HTTPClientTransport(endpoint: url, configuration: configuration, streaming: streaming, authorizer: authorizer, requestModifier: { request in
            var request = request
            for (field, value) in resolved { request.setValue(value, forHTTPHeaderField: field) }
            return RedirectRefusingProtocol.reportingRedirects(request)
        })
    }

    static func remoteConfiguration(requestTimeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = requestTimeout
        RedirectRefusingProtocol.install(in: configuration)
        return configuration
    }
}

/// SDK 的 Client + 传输(+ 本地进程)
final class SDKConnection: MCPConnection, @unchecked Sendable {
    private let client: Client
    private let transport: any Transport
    private let process: StdioServerProcess?
    /// 能网页登录的远程 server 才有:把 SDK 包过一层的登录失败认回来
    private let authorizer: MCPLoginAuthorizer?
    private let lock = NSLock()
    private var disconnected = false

    init(client: Client, transport: any Transport, process: StdioServerProcess?, authorizer: MCPLoginAuthorizer? = nil) {
        self.client = client
        self.transport = transport
        self.process = process
        self.authorizer = authorizer
    }

    func listTools() async throws -> [MCP.Tool] {
        var tools: [MCP.Tool] = []
        var cursor: String?
        repeat {
            let page = try await MCPLoginAuthorizer.sending(by: authorizer) { try await client.listTools(cursor: cursor) }
            tools += page.tools
            cursor = page.nextCursor
        } while cursor != nil
        return tools
    }

    func callTool(name: String, arguments: [String: MCP.Value]) async throws -> (content: [MCP.Tool.Content], isError: Bool?) {
        try await MCPLoginAuthorizer.sending(by: authorizer) { try await client.callTool(name: name, arguments: arguments) }
    }

    func disconnect() async {
        let first = lock.withLock { () -> Bool in
            defer { disconnected = true }
            return !disconnected
        }
        guard first else { return }
        authorizer?.close()
        await client.disconnect()
        await transport.disconnect()
        await process?.stop()
    }

    var stderrTail: [String] { process?.stderrTail() ?? [] }

    /// 远程连接没有「对端没了」的通知(HTTP 传输不报这个),只有本地进程看得出退出
    var isPeerGone: Bool { process?.hasExited ?? false }
}

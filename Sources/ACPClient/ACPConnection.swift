import Foundation
import ProcessRunner
import SessionCore
import Synchronization

/// 怎么拉起一个外部 agent
public struct ACPLaunch: Sendable, Equatable {
    /// 可执行文件的完整路径
    public let command: String
    public let arguments: [String]
    public let environment: [String: String]
    /// 在哪个目录里干
    public let folder: URL

    public init(command: String, arguments: [String], environment: [String: String], folder: URL) {
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.folder = folder
    }
}

/// 与一个外部 agent 的一条连接(ADR-0072):Agent Client Protocol v1,子进程的标准输入输出上一行一条 JSON-RPC。
/// 一条连接一场会话。收到的按先后一条条处理:一轮的结果交出去之前,它前面的进展都已经处理完
public final class ACPConnection: Sendable {
    public struct Handlers: Sendable {
        let update: @Sendable (ACPUpdate) async -> Void
        let permission: @Sendable (ACPPermissionRequest) async -> ACPPermissionRequest.Choice?

        /// `permission` 回 nil = 取消(一轮被停掉时)
        public init(update: @escaping @Sendable (ACPUpdate) async -> Void,
                    permission: @escaping @Sendable (ACPPermissionRequest) async -> ACPPermissionRequest.Choice?) {
            self.update = update
            self.permission = permission
        }
    }

    private struct State {
        var lastID = 0
        var waiting: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
        var failure: ACPError?
        /// 叫停过:之后才来问的一律按取消回
        var isInterrupted = false
        var session: String?
        /// 在等用户点的那些放行
        var asking: [UUID: Task<Void, Never>] = [:]
        /// 在等回音的插话:插进去了要在读下一行之前做的事
        var landings: [Int: @Sendable () async -> Void] = [:]
    }

    /// 握手、建会话这类不经模型的请求最多等多久
    private static let replyTimeout = Duration.seconds(60)
    private static let steeringMethod = "_session/steering"

    private let process: StdioServerProcess
    private let input: FileHandle
    private let handlers: Handlers
    private let state = Mutex(State())
    /// 写要排队,也不能卡住调用方:对方不读时管道会写满
    private let writer = DispatchQueue(label: "vela.acp-writer", qos: .userInitiated)

    /// 拉起进程,还没握手
    public init(_ launch: ACPLaunch, handlers: Handlers) throws {
        let process = StdioServerProcess()
        let (lines, feed) = AsyncStream.makeStream(of: String.self)
        let endpoints = try process.start(command: launch.command, arguments: launch.arguments, environment: launch.environment,
                                          currentDirectory: launch.folder, onExit: { _ in
                                              // 它起的后台进程可能还握着输出那一头,等不到读完:给剩下的一秒,就当读完了
                                              Task {
                                                  try? await Task.sleep(for: .seconds(1))
                                                  feed.finish()
                                              }
                                          })
        self.process = process
        self.handlers = handlers
        input = endpoints.input
        StdioServerProcess.readLines(endpoints.output, onLine: { feed.yield($0) }, onEnd: { feed.finish() })
        Task.detached { [weak self] in
            for await line in lines { await self?.receive(line) }
            await process.waitForStderr(for: .milliseconds(500))
            self?.close(ACPError("进程退出了" + Self.lastWords(process)))
        }
    }

    public func initialize(version: String) async throws -> ACPCapabilities {
        let reply = try await request("initialize", [
            "protocolVersion": .number(1),
            "clientCapabilities": .object([:]),
            "clientInfo": .object(["name": .string("Vela"), "version": .string(version)]),
        ], timeout: Self.replyTimeout)
        guard reply["protocolVersion"]?.doubleValue == 1 else { throw ACPError("它说的协议版本这边不支持") }
        return ACPCapabilities(reply)
    }

    public func newSession(in folder: URL) async throws -> String {
        let reply = try await request("session/new", Self.location(folder), timeout: Self.replyTimeout)
        guard let id = reply["sessionId"]?.stringValue, !id.isEmpty else { throw ACPError("它没给会话号") }
        state.withLock { $0.session = id }
        return id
    }

    /// 接回原来那场
    public func reopen(_ session: String, in folder: URL, capabilities: ACPCapabilities) async throws {
        guard capabilities.resumes || capabilities.loads else { throw ACPError("它接不回以前的会话") }
        _ = try await request(capabilities.resumes ? "session/resume" : "session/load",
                              Self.location(folder).merging(["sessionId": .string(session)]) { $1 }, timeout: Self.replyTimeout)
        state.withLock { $0.session = session }
    }

    /// 说一句,等它这一轮做完(不设上限:与 Vela 自己的任务一样,由用户停)
    public func prompt(_ text: String) async throws -> ACPStopReason {
        ACPStopReason(try await request("session/prompt", try message(text), timeout: nil)["stopReason"]?.stringValue ?? "")
    }

    /// 往正在跑的这一轮里插一句;它已经做完了、没插进去回 false。插进去了先做完 `landed` 再读它的下一行:
    /// 紧跟着来的进展一定排在它后面。只靠返回值的话,调用方恢复执行可能落在那些进展之后
    public func steer(_ text: String, landed: @escaping @Sendable () async -> Void) async throws -> Bool {
        let idle = JSONValue.object(["steering": .object(["idleBehavior": .string("promptRequired")])])
        let reply = try await request(Self.steeringMethod, try message(text).merging(["_meta": idle]) { $1 },
                                      timeout: Self.replyTimeout, landed: landed)
        return Self.isInjected(reply)
    }

    private static func isInjected(_ reply: JSONValue?) -> Bool {
        reply?["outcome"]?.stringValue == "injected"
    }

    /// 停下正在跑的这一轮:挂着的放行按取消回,给它 `grace` 自己收尾,到点还没完就连进程一起收掉
    public func interrupt(grace: Duration) {
        let (session, asking) = state.withLock { state in
            state.isInterrupted = true
            return (state.session, state.asking)
        }
        asking.values.forEach { $0.cancel() }
        if let session { send(["method": .string("session/cancel"), "params": .object(["sessionId": .string(session)])]) }
        Task {
            if session != nil { try? await Task.sleep(for: grace) }
            await stop()
        }
    }

    /// 收掉子进程(先断输入,再逐级杀整组),它放到后台、还在组里的一起收
    public func stop() async {
        close(ACPError("连接已关"))
        await process.stop()
        await process.reapGroup()
    }

    // MARK: - 收发

    private func request(_ method: String, _ params: [String: JSONValue], timeout: Duration?,
                         landed: (@Sendable () async -> Void)? = nil) async throws -> JSONValue {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        let timer = timeout.map { limit in
            Task { [weak self] in
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                self?.settle(id, .failure(ACPError("\(method) 等了 \(limit.components.seconds) 秒没有回音")))
            }
        }
        defer {
            timer?.cancel()
            state.withLock { $0.landings[id] = nil }
        }
        if let landed { state.withLock { $0.landings[id] = landed } }
        return try await withCheckedThrowingContinuation { continuation in
            let failure = state.withLock { state in
                if state.failure == nil { state.waiting[id] = continuation }
                return state.failure
            }
            if let failure { return continuation.resume(throwing: failure) }
            send(["id": .number(Double(id)), "method": .string(method), "params": .object(params)])
        }
    }

    private func send(_ message: [String: JSONValue]) {
        let line = JSONValue.object(message.merging(["jsonrpc": .string("2.0")]) { $1 }).encoded() + "\n"
        writer.async { [weak self, input] in
            guard let self, self.state.withLock({ $0.failure == nil }) else { return }
            // 写不进去就是对方没了:读的那一头会读到头,由那边收场
            try? input.write(contentsOf: Data(line.utf8))
        }
    }

    private func receive(_ line: String) async {
        // 有的 agent 会往标准输出打日志:不是消息的跳过
        guard let message = JSONValue.parse(line), case .object = message else { return }
        let params = message["params"] ?? .null
        switch (message["method"]?.stringValue, message["id"]) {
        case ("session/update", _):
            await handlers.update(ACPUpdate(params["update"] ?? .null))
        case ("session/request_permission", let id?):
            guard let asked = ACPPermissionRequest(params) else { return refuse(id, code: -32602, "看不懂要放行什么") }
            ask(asked, id: id)
        case (let method?, let id?):
            refuse(id, code: -32601, "不支持 \(method)")
        case (nil, let id?):
            guard let number = id.doubleValue.map({ Int($0) }) else { return }
            let landed = state.withLock { $0.landings.removeValue(forKey: number) }
            if Self.isInjected(message["result"]) { await landed?() }
            settle(number, message["error"].map { .failure(ACPError(reply: $0)) } ?? .success(message["result"] ?? .null))
        default: break
        }
    }

    /// 等用户点可能很久:另起一条等,别的消息照收
    private func ask(_ asked: ACPPermissionRequest, id: JSONValue) {
        let key = UUID()
        let isInterrupted = state.withLock { state in
            guard state.failure == nil, !state.isInterrupted else { return state.isInterrupted }
            state.asking[key] = Task { [weak self, handlers] in
                let choice = await handlers.permission(asked)
                self?.send(["id": id, "result": asked.reply(choice)])
                self?.state.withLock { $0.asking[key] = nil }
            }
            return false
        }
        if isInterrupted { send(["id": id, "result": asked.reply(nil)]) }
    }

    private func refuse(_ id: JSONValue, code: Int, _ reason: String) {
        send(["id": id, "error": .object(["code": .number(Double(code)), "message": .string(reason)])])
    }

    private func settle(_ id: Int, _ result: Result<JSONValue, any Error>) {
        state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(with: result)
    }

    /// 在等回音的全部以这个错结束,之后也不再发
    private func close(_ failure: ACPError) {
        let (waiting, asking) = state.withLock { state in
            if state.failure == nil { state.failure = failure }
            defer { state.waiting = [:] }
            return (state.waiting, state.asking)
        }
        asking.values.forEach { $0.cancel() }
        waiting.values.forEach { $0.resume(throwing: failure) }
    }

    private static func location(_ folder: URL) -> [String: JSONValue] {
        ["cwd": .string(folder.path), "mcpServers": .array([])]
    }

    private func message(_ text: String) throws -> [String: JSONValue] {
        guard let session = state.withLock({ $0.session }) else { throw ACPError("还没有会话") }
        return ["sessionId": .string(session), "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])]
    }

    private static func lastWords(_ process: StdioServerProcess) -> String {
        let tail = process.stderrTail(3).joined(separator: "\n")
        return tail.isEmpty ? "" : ":\(tail)"
    }
}

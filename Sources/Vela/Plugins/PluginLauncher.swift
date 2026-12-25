import CommonTools
import Foundation
import MCPServer
import Plugins
import Synchronization

/// 一个插件的 `services` 进程怎么起:备环境变量与令牌、套沙箱、记下进程号;退了把令牌作废(设计 c.3、e.2)
struct PluginLauncher: PluginConnecting {
    let plugin: String
    let folder: URL
    let code: URL
    let data: URL
    let host: PluginHost

    func spawn(_ spec: PluginProcessSpec, onExit: @escaping @Sendable (String) -> Void) async throws -> any PluginRunning {
        try prepareData()
        let process = PluginProcessID(plugin: plugin, service: spec.name)
        let endpoint = try await host.endpoint(process)
        let token = endpoint.token
        host.watch(token)
        let release: @Sendable () -> Void = { [host] in
            endpoint.revoke()
            host.unwatch(token)
            host.lost(process)
        }
        do {
            var environment = await host.environment()
            let command = try await resolve(spec.command, environment: environment)
            environment.merge(spec.environment) { _, declared in declared }
            environment["VELA_EVENT_URL"] = endpoint.url
            environment["VELA_EVENT_TOKEN"] = token
            let (executable, arguments) = await sandboxed(command, spec.arguments)
            let label = "插件 \(plugin)/\(spec.name)"
            let child = PluginChild(release: release, forget: host.leftovers.forget)
            let process = try PluginProcess(
                .init(executable: executable, arguments: arguments, environment: environment, directory: code),
                onLine: { [host] in host.log("\(label): \($0)") },
                onExit: { [host] reason in
                    host.log("\(label) \(reason)")
                    child.finish()
                    onExit(reason)
                })
            guard host.processes.add(process) else {
                PluginProcess.terminate([process])
                throw PluginLaunchError("Vela 正在退出")
            }
            host.leftovers.record(process.processID, plugin: plugin)
            child.attach(process, roster: host.processes)
            return child
        } catch {
            release()
            throw error
        }
    }

    /// 插件写得进的只有这个目录:它指到插件目录外面就不起(放行会跟着指过去)
    private func prepareData() throws {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard data.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/") else {
            throw PluginLaunchError("data 目录指到了插件目录外面")
        }
    }

    private func resolve(_ command: String, environment: [String: String]) async throws -> String {
        let path = command.contains("/") && !command.hasPrefix("/") ? code.appendingPathComponent(command).path : command
        do {
            return try await LoginShellPath.shared.resolve(path, environment: environment)
        } catch {
            throw PluginLaunchError(error.localizedDescription)
        }
    }

    private func sandboxed(_ command: String, _ arguments: [String]) async -> (String, [String]) {
        let profile = WriteSandbox.profile(home: host.home, denying: [folder.deletingLastPathComponent(), folder],
                                           allowing: [data])
        let usable = await host.sandboxUsable(profile)
        host.sandboxed(plugin, usable)
        guard usable else { return (command, arguments) }
        return (WriteSandbox.executable, ["-p", profile, command] + arguments)
    }
}

/// 进程要用到的应用里的东西
struct PluginHost: Sendable {
    struct Endpoint: Sendable {
        let url: String
        let token: String
        let revoke: @Sendable () -> Void
    }

    let home: URL
    /// 给进程的基本环境变量(HOME、PATH 等),不继承 Vela 自己的
    let environment: @Sendable () async -> [String: String]
    /// 开着 /events 入口(没开就开)、给这个进程发一把令牌
    let endpoint: @Sendable (PluginProcessID) async throws -> Endpoint
    let watch: @Sendable (String) -> Void
    let unwatch: @Sendable (String) -> Void
    /// 进日志前要抹过密钥,由给的一方做
    let log: @Sendable (String) -> Void
    let notice: @Sendable (String) -> Void
    let leftovers: PluginLeftovers
    let processes: PluginProcesses
    /// 这个进程没了:它手上的动作要有个交代
    var lost: @Sendable (PluginProcessID) -> Void = { _ in }
    /// 这份沙箱规则起得来吗
    var sandboxUsable: @Sendable (String) async -> Bool = { await WriteSandbox.isUsable($0) }
    /// 这个插件的进程这次套没套上沙箱
    var sandboxed: @Sendable (String, Bool) -> Void = { _, _ in }
}

/// 在跑的进程名册:应用退出时一次收完。收过之后不让新的进来
final class PluginProcesses: Sendable {
    private let state = Mutex((closed: false, processes: [Int32: PluginProcess]()))

    func add(_ process: PluginProcess) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.processes[process.processID] = process
            return true
        }
    }

    func remove(_ pid: Int32) {
        state.withLock { $0.processes[pid] = nil }
    }

    /// 堵住调用线程(最多约 1 秒)
    func terminateAll() {
        let processes = state.withLock { state in
            state.closed = true
            return Array(state.processes.values)
        }
        PluginProcess.terminate(processes)
    }
}

/// 交给 PluginService 的那一个:停稳或自己退了之后,令牌作废、从名册与记录里去掉(只做一次)
private final class PluginChild: PluginRunning {
    private struct State {
        var process: PluginProcess?
        var roster: PluginProcesses?
        var exited = false
    }

    private let state = Mutex(State())
    private let release: @Sendable () -> Void
    private let forget: @Sendable (Int32) -> Void

    init(release: @escaping @Sendable () -> Void, forget: @escaping @Sendable (Int32) -> Void) {
        self.release = release
        self.forget = forget
    }

    func attach(_ process: PluginProcess, roster: PluginProcesses) {
        state.withLock {
            $0.process = process
            $0.roster = roster
        }
    }

    /// 组长退了:令牌作废。它起的子孙由 `stop` 收
    func finish() {
        let first = state.withLock { state in
            defer { state.exited = true }
            return !state.exited
        }
        if first { release() }
    }

    func stop() async {
        let (process, roster) = state.withLock { ($0.process, $0.roster) }
        await process?.stop()
        finish()
        guard let process else { return }
        roster?.remove(process.processID)
        forget(process.processID)
    }
}

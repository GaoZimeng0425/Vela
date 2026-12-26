import CommonTools
import Foundation
import MCPServer
import Plugins
import Synchronization

/// 一个插件的 `services` 进程怎么起:备环境变量与令牌、套沙箱、记下进程号;退了把令牌作废(设计 c.3、e.2)
struct PluginLauncher: PluginConnecting {
    let plugin: String
    let folder: URL
    let host: PluginHost

    func spawn(_ spec: PluginProcessSpec, onExit: @escaping @Sendable (String) -> Void) async throws -> any PluginRunning {
        let data = try prepareData()
        // 代码目录每次拉起都从定义里取:来源改了地方,重起就在新地方跑
        let code = spec.environment["CLAUDE_PLUGIN_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? folder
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
            let command = try await resolve(spec.command, in: code, environment: environment)
            environment.merge(spec.environment) { _, declared in declared }
            environment["VELA_EVENT_URL"] = endpoint.url
            environment["VELA_EVENT_TOKEN"] = token
            let (executable, arguments) = await sandboxed(process, command, spec.arguments, allowing: data)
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

    /// 插件写得进的只有这个目录,所以它得是插件目录里的真目录,不能是链接(放行会跟着指过去)。
    /// 返回解析好的路径:放行就用这一份,不再解析第二回,之后被换成链接也放不到别处
    private func prepareData() throws -> String {
        guard let resolved = realpath(folder.path, nil) else { throw PluginLaunchError("插件目录不见了") }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/data"
        let failed = mkdir(path, 0o700) != 0 && errno != EEXIST
        var info = stat()
        guard !failed, lstat(path, &info) == 0 else { throw PluginLaunchError("data 目录建不出来") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw PluginLaunchError("data 不是一个真目录(不能是链接)") }
        return path
    }

    private func resolve(_ command: String, in code: URL, environment: [String: String]) async throws -> String {
        let path = command.contains("/") && !command.hasPrefix("/") ? code.appendingPathComponent(command).path : command
        do {
            return try await LoginShellPath.shared.resolve(path, environment: environment)
        } catch MCPClientError.commandNotFound(_, let searched) {
            throw PluginLaunchError(Self.notFound(command, at: path, searched: searched))
        } catch MCPClientError.timedOut {
            throw PluginLaunchError("取登录 shell 的 PATH 超时,没法找命令「\(command)」")
        } catch MCPClientError.launchFailed(let reason) {
            throw PluginLaunchError(reason)
        }
    }

    private static func notFound(_ command: String, at path: String, searched: String) -> String {
        guard path.contains("/") else { return "在 PATH 里找不到命令「\(command)」(找过:\(searched))" }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return "「\(command)」不存在" }
        return isDirectory.boolValue ? "「\(command)」是个目录" : "「\(command)」没有执行权限"
    }

    private func sandboxed(_ process: PluginProcessID, _ command: String, _ arguments: [String],
                           allowing data: String) async -> (String, [String]) {
        let literal = data.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        // 本机仓库里的代码改了不会要求重看,所以一个插件不能改别的插件(和自己)的。后写的规则盖过先写的
        let denied = [folder.deletingLastPathComponent(), folder] + host.repositories()
        let profile = WriteSandbox.profile(home: host.home, denying: denied)
            + "\n(allow file-write* (subpath \"\(literal)\"))"
        let usable = await host.sandboxUsable(profile)
        host.sandboxed(process, usable)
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
    /// 这个进程这次套没套上沙箱
    var sandboxed: @Sendable (PluginProcessID, Bool) -> Void = { _, _ in }
    /// 登记过的本机仓库,沙箱里不让写
    var repositories: @Sendable () -> [URL] = { [] }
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

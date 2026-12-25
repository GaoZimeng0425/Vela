import EventCore
import Foundation
import Plugins
import Synchronization

/// 插件的接线(ADR-0045):扫 `~/.vela/plugins`,每个开着的一个 PluginService;`/events` 入口在头一个进程要起时才开。
actor PluginMounting {
    /// 应用里的东西,测试给假的
    struct Parts: Sendable {
        /// ~/.vela/plugins
        let root: URL
        let home: URL
        let environment: @Sendable () async -> [String: String]
        let deliver: @Sendable (SourceEvent) async -> IntakeOutcome
        let watch: @Sendable (String) -> Void
        let unwatch: @Sendable (String) -> Void
        let log: @Sendable (String) -> Void
        /// 对话窗口里的一行
        let notice: @Sendable (String) -> Void
    }

    /// 别的线程要碰的:入口看到的动静找到插件,退出时收进程
    private struct Board {
        var services: [String: PluginService] = [:]
        var instructions: [String: String] = [:]
        var events: PluginEventSource?
    }

    private final class Shared: Sendable {
        let board = Mutex(Board())
        let processes = PluginProcesses()
    }

    private let parts: Parts
    private let store: PluginStore
    private let leftovers: PluginLeftovers
    private nonisolated let shared = Shared()
    private var plans: [String: PluginPlan] = [:]
    private var listening: Task<(source: PluginEventSource, port: UInt16), Error>?
    private var tail: Task<String?, Never>?

    init(_ parts: Parts) {
        self.parts = parts
        store = PluginStore(root: parts.root)
        leftovers = PluginLeftovers(file: parts.root.appendingPathComponent(".running.json"))
    }

    /// 启动时一次:先清掉上次残留的进程,再起开着的
    func start() async {
        leftovers.clean()
        _ = await reload()
    }

    /// 重扫目录:新开的起、关了删了的停、定义变了或停下了的重起。返回给用户看的一段;一个插件也没有为 nil
    func reload() async -> String? {
        let previous = tail
        let next = Task {
            _ = await previous?.value
            return await self.rescan()
        }
        tail = next
        return await next.value
    }

    /// 应用退出:先关入口,再收进程(设计 c.5)。堵住调用线程,最多约 2 秒
    nonisolated func stopForExit() {
        if let events = shared.board.withLock({ $0.events }) {
            // 入口的 stop 不在主线程上调
            let closed = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                events.stop()
                closed.signal()
            }
            _ = closed.wait(timeout: .now() + 1)
        }
        shared.processes.terminateAll()
    }

    func state(of name: String) -> PluginState? {
        shared.board.withLock { $0.services[name] }?.state
    }

    private func rescan() async -> String? {
        let installed = await store.installed()
        let system = await parts.environment()
        let previous = plans
        plans = Dictionary(uniqueKeysWithValues: installed.map { ($0.name, PluginPlan.make($0, system: system)) })
        shared.board.withLock { board in
            board.instructions = Dictionary(uniqueKeysWithValues: installed.compactMap { plugin in
                plugin.record?.reportInstruction.map { (plugin.name, $0) }
            })
        }
        await stopUnwanted()
        let running = plans.compactMap { name, plan -> PluginService? in
            guard case .ready = plan.verdict else { return nil }
            plan.secrets.forEach(parts.watch)
            if let service = shared.board.withLock({ $0.services[name] }) {
                if previous[name]?.verdict != plan.verdict || isStopped(service) { service.restart() }
                return service
            }
            return launch(name)
        }
        for service in running { await service.settled() }
        guard !installed.isEmpty else { return nil }
        let lines = installed.map { plugin in
            plans[plugin.name, default: PluginPlan(verdict: .off)].line(plugin.name, state: state(of: plugin.name))
        }
        return "插件:" + lines.joined(separator: ";")
    }

    private func isStopped(_ service: PluginService) -> Bool {
        if case .failed(let failure) = service.state { failure.retryAt == nil } else { false }
    }

    /// 关了、删了、现在起不了的:停稳了才丢
    private func stopUnwanted() async {
        let unwanted = shared.board.withLock { board in
            board.services.filter { name, _ in
                if case .ready = plans[name]?.verdict { false } else { true }
            }
        }
        for (name, service) in unwanted {
            service.stop()
            await service.settled()
            shared.board.withLock { $0.services[name] = nil }
        }
    }

    private func launch(_ name: String) -> PluginService {
        let folder = parts.root.appendingPathComponent(name, isDirectory: true)
        let launcher = PluginLauncher(plugin: name, folder: folder, code: codeDirectory(of: name),
                                      data: folder.appendingPathComponent("data", isDirectory: true), host: host())
        let notice = parts.notice
        let service = PluginService(
            launch: { [weak self] in try await self?.current(name) ?? .services([]) },
            connection: launcher,
            onChange: { state in
                guard case .failed(let failure) = state, failure.retryAt == nil else { return }
                notice("插件「\(name)」停下了:\(failure.reason)。改好后 /reload 再试")
            })
        shared.board.withLock { $0.services[name] = service }
        service.start()
        return service
    }

    private func codeDirectory(of name: String) -> URL {
        if case .ready(let specs) = plans[name]?.verdict, let root = specs.first?.environment["CLAUDE_PLUGIN_ROOT"] {
            return URL(fileURLWithPath: root, isDirectory: true)
        }
        return parts.root.appendingPathComponent(name, isDirectory: true)
    }

    /// 启动时现取的定义(最近一次扫出来的那份)
    private func current(_ name: String) throws -> PluginLaunch {
        switch plans[name]?.verdict {
        case .ready(let specs): .services(specs)
        case .needsConfig(let missing): .needsConfig(missing)
        case .blocked(let reason): throw PluginLaunchError(reason)
        case .off, nil: .services([])
        }
    }

    private func host() -> PluginHost {
        PluginHost(
            home: parts.home, environment: parts.environment,
            endpoint: { [weak self] process in
                guard let self else { throw PluginLaunchError("Vela 正在退出") }
                return try await self.endpoint(for: process)
            },
            watch: parts.watch, unwatch: parts.unwatch, log: parts.log, notice: parts.notice,
            leftovers: leftovers, processes: shared.processes)
    }

    // MARK: - /events 入口

    private func endpoint(for process: PluginProcessID) async throws -> PluginHost.Endpoint {
        let (source, port) = try await listen()
        let token = source.issueToken(for: process)
        return PluginHost.Endpoint(url: "http://127.0.0.1:\(port)/events", token: token,
                                   revoke: { source.revoke(token: token) })
    }

    /// 头一个进程要起时开;几个同时要,只开一次
    private func listen() async throws -> (source: PluginEventSource, port: UInt16) {
        if let listening { return try await listening.value }
        let source = shared.board.withLock { $0.events } ?? makeSource()
        shared.board.withLock { $0.events = source }
        let failed = onListenerFailure
        let opening = Task {
            let port = try await source.start(port: 0, onFailed: failed)
            return (source: source, port: port)
        }
        listening = opening
        do {
            return try await opening.value
        } catch {
            listening = nil
            throw PluginLaunchError("Vela 的 /events 入口没开起来(\(error.localizedDescription))")
        }
    }

    private func makeSource() -> PluginEventSource {
        let shared = shared
        return PluginEventSource(
            exchange: NoPluginActions(),
            instruction: { plugin in
                shared.board.withLock { $0.instructions[plugin] } ?? PluginEventSource.defaultInstruction
            },
            presence: { presence in
                let (process, signal): (PluginProcessID, PluginSignal) = switch presence {
                case .holding(let process): (process, .holding)
                case .released(let process): (process, .released)
                case .posted(let process): (process, .posted)
                }
                shared.board.withLock { $0.services[process.plugin] }?.note(signal, service: process.service)
            },
            deliver: parts.deliver)
    }

    private var onListenerFailure: @Sendable () -> Void {
        { [weak self] in Task { [weak self] in await self?.listenerFailed() } }
    }

    /// 监听中途断了:先用原端口重开;拿不回来就换一个,插件都重起一遍
    private func listenerFailed() async {
        guard let listening, let old = try? await listening.value else { return }
        if (try? await old.source.start(port: old.port, onFailed: onListenerFailure)) != nil { return }
        parts.log("插件:/events 的端口 \(old.port) 拿不回来了,换一个,插件重起")
        old.source.stop()
        self.listening = nil
        shared.board.withLock { Array($0.services.values) }.forEach { $0.restart() }
    }
}

/// 动作还没接上时入口对面的那一方:没有动作可领
private struct NoPluginActions: PluginActionExchange {
    func next(for process: PluginProcessID, waiting: Duration) async -> PluginJob? {
        try? await Task.sleep(for: waiting)
        return nil
    }

    func report(_ number: String, from process: PluginProcessID, ok: Bool, content: String) async -> IntakeOutcome? {
        nil
    }
}

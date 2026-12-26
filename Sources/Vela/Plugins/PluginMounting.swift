import AgentCore
import CommonTools
import EventCore
import Foundation
import Plugins
import Session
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
        /// 敏感参数存在这里(钥匙串)
        let secrets: ConfigSecrets
        /// 「给谁用」写在 agent 的配置文件里
        let agents: AgentConfigStore
        /// 各场对话里的「本次一直同意」:插件停掉、重起后把它那几类清掉
        let consents: ConversationBook
        /// 移除的插件往哪扔
        var trash: @Sendable (URL) throws -> Void = PluginStore.moveToTrash
        /// 测试换成拉本机假仓库的那一份;nil = 按 `root` 与 `trash` 建
        var store: PluginStore?
        let log: @Sendable (String) -> Void
        /// 对话窗口里的一行
        let notice: @Sendable (String) -> Void
        var clock: any PluginClock = SystemPluginClock()
        /// 动作参数里的密钥引用换成真值
        var reveal: @Sendable (Data) async -> Result<Data, PluginRevealFailure> = { .success($0) }
        /// 服务回的话先过密钥那一层
        var screen: @Sendable (String) async -> String = { $0 }
        /// 沙箱的探针
        var sandboxUsable: @Sendable (String) async -> Bool = { await WriteSandbox.isUsable($0) }
        /// 给用户看的字(提示、/reload 摘要)先抹过密钥
        var redact: @Sendable (String) -> String = { $0 }
    }

    /// 别的线程要碰的:入口看到的动静找到插件,退出时收进程
    struct Board {
        var services: [String: PluginService] = [:]
        var instructions: [String: String] = [:]
        /// 开着、起得来的插件里能给 agent 用的动作
        var actions: [String: [PluginActionEntry]] = [:]
        var events: PluginEventSource?
        /// 这次起来没套上沙箱的进程;提示过的插件另记,重起不再弹
        var unsandboxed: Set<PluginProcessID> = []
        var warned: Set<String> = []
        /// 登记过的本机仓库(单独的插件是它自己的目录):里面的代码插件进程不能改。起进程时现取,
        /// 之后才添加的仓库,对已经在跑的插件要到它下次重启才生效
        var repositories: [URL] = []
        /// 给用户看的字里要换掉的敏感参数值(插件 → 值 → 参数名)。换过值的旧值留着:旧进程晚到的字里还是它
        var sensitive: [String: [String: String]] = [:]
    }

    final class Shared: Sendable {
        let board = Mutex(Board())
        let processes = PluginProcesses()
        let logs = PluginLogs()
        let changes = PluginChanges()
    }

    let parts: Parts
    let store: PluginStore
    private let leftovers: PluginLeftovers
    private nonisolated let ledger: PluginActionLedger
    nonisolated let shared: Shared
    private var plans: [String: PluginPlan] = [:]
    private var listening: Task<(source: PluginEventSource, port: UInt16), Error>?
    private var tail: Task<Void, Never>?
    /// agent 配置改过之后走一次重新加载(组装根给)
    private var onAgentsChanged: @Sendable () async -> Void = {}
    /// 工具目录装不下、没给 agent 的动作(插件 → 动作名);同一批只提示一次
    private(set) var omitted: [String: [String]] = [:]
    /// `start()` 清完残留之前不起进程:早起的会被当成上次残留收掉
    private var started = false

    init(_ parts: Parts) {
        self.parts = parts
        store = parts.store ?? PluginStore(root: parts.root, trash: parts.trash)
        leftovers = PluginLeftovers(file: parts.root.appendingPathComponent(".running.json"))
        let shared = Shared()
        self.shared = shared
        ledger = PluginActionLedger(.init(
            clock: parts.clock,
            availability: { process in
                guard let service = shared.board.withLock({ $0.services[process.plugin] }) else { return .off }
                return service.isConnected(process.service) ? .ready : .notReady
            },
            reveal: parts.reveal, screen: parts.screen,
            longChain: { parts.notice("插件这件事已经来回 \($0) 次了,还在继续。不想让它再做,停掉当前这一轮。") }))
    }

    /// 启动时一次:先清掉上次残留的进程,再起开着的
    func start() async {
        leftovers.clean()
        started = true
        _ = await reload()
    }

    /// 重扫目录:新开的起、关了删了的停、定义变了或停下了的重起。返回给用户看的一段;一个插件也没有为 nil
    func reload() async -> String? {
        guard started else { return nil }
        return await queued {
            let summary = await self.rescan(reviving: nil)
            self.shared.changes.send()
            return summary
        }
    }

    /// 改插件的事一件接一件做
    func queued<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) async -> Value {
        let previous = tail
        let next = Task {
            await previous?.value
            return await work()
        }
        tail = Task { _ = await next.value }
        return await next.value
    }

    /// 设置页的动作做完当场生效。`reviving`:停下了的里面只重试这几个
    func apply(reviving: Set<String> = []) async {
        if started { _ = await rescan(reviving: reviving) }
        shared.changes.send()
    }

    func restarting(_ name: String) async {
        let before = plans[name]?.verdict
        await apply()
        // 定义变了的,上面那一遍已经重起过
        guard plans[name]?.verdict == before, let service = shared.board.withLock({ $0.services[name] }) else { return }
        forgetConsent(for: name)
        await ledger.drain(name, limit: .seconds(3), restarting: true)
        forgetSandboxing(of: name)
        service.restart()
        await service.settled()
        forgetConsent(for: name)
    }

    /// 之前点的同意是对停掉、换掉之前那一份的。插件名里没有斜杠,带上它就不会清到名字相近的别家
    private func forgetConsent(for name: String) {
        parts.consents.forgetAll(prefix: "mcp-tool:plugin_\(name)/")
    }

    func whenAgentsChange(_ reload: @escaping @Sendable () async -> Void) {
        onAgentsChanged = reload
    }

    /// 重新加载会回到 `reload()` 排队,所以只能在队外面叫
    func reloadAgents() async {
        await onAgentsChanged()
    }

    nonisolated var agents: PluginAgents { PluginAgents(store: parts.agents) }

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

    /// /events 入口;还没开过为 nil
    nonisolated var eventSource: PluginEventSource? { shared.board.withLock { $0.events } }

    // MARK: - 动作

    /// 这个 agent 的工具目录:挂了插件的,接上那几个插件的动作。`handle`:它此刻的产出句柄
    nonisolated func tools(for profile: AgentProfile, local: any ToolExecuting, caller: PluginCaller,
                           handle: @escaping @MainActor @Sendable () -> EmitHandle?,
                           asked: @escaping @MainActor @Sendable (String, Bool) -> Void = { _, _ in }) -> any ToolExecuting {
        let names = profile.plugins
        guard !names.isEmpty else { return local }
        let shared = shared
        let actions: @Sendable () -> [PluginActionEntry] = {
            shared.board.withLock { board in names.flatMap { board.actions[$0] ?? [] } }
        }
        let plugins = PluginActionTools(caller: caller, actions: actions, ledger: ledger, handle: handle, asked: asked)
        // 工具名单对插件的工具同样生效(和 MCP 工具一样);干活 Agent 的挂在运行器那层名单之外,这里自己过一遍
        let listed: any ToolExecuting = profile.toolNames.map { AllowlistedTools(inner: plugins, names: $0) } ?? plugins
        // 插件的排前面:认不出的 mcp__ 名字仍旧落到原来最后那一份上
        return CombinedTools([listed, local])
    }

    /// 做成了、还没告诉过这个 agent 的那几行
    nonisolated func notes(for caller: PluginCaller) async -> [String] {
        await ledger.takeCompleted(for: caller).map(PluginOutcome.note)
    }

    /// 先给上次没有结果的补失败,再接上插件节点(设计 c.5)
    nonisolated func connect(to hub: EventHub, boundary: Int) async {
        await PluginActionRecovery.run(hub: hub)
        await hub.connect(PluginNode(startupBoundary: boundary) { [ledger] number, handle in
            await ledger.offer(number, handle: handle)
        })
    }

    func state(of name: String) -> PluginState? {
        shared.board.withLock { $0.services[name] }?.state
    }

    /// 最近打印的几行。进来时抹过一遍,出去前再抹一遍:后来才认出来的值也要换掉
    func log(of name: String) -> [String] {
        let (naming, redact) = (naming(name), parts.redact)
        return shared.logs.lines(of: name).map { redact(naming($0)) }
    }

    /// `reviving`:停下了的里面重试哪几个;nil = 全部
    private func rescan(reviving: Set<String>?) async -> String? {
        let installed = await turningOffChanged(store.installed())
        // 一个插件也没有就不取环境变量:头一次取要起一个登录 shell
        let system = installed.isEmpty ? [:] : await parts.environment()
        let previous = plans
        let keychain = Dictionary(uniqueKeysWithValues: installed.map {
            ($0.name, PluginKeychain.read($0, from: parts.secrets))
        })
        plans = Dictionary(uniqueKeysWithValues: installed.map {
            ($0.name, PluginPlan.make($0, system: system, keychain: keychain[$0.name] ?? .init()))
        })
        shared.board.withLock { board in
            board.repositories = installed.compactMap { plugin in
                guard case let .folder(path, repository)? = plugin.record?.source else { return nil }
                return URL(fileURLWithPath: repository ?? path, isDirectory: true)
            }
            for plugin in installed {
                let found = PluginRedaction.values(of: plugin, keychain: keychain[plugin.name] ?? .init())
                board.sensitive[plugin.name, default: [:]].merge(found) { _, new in new }
            }
            board.instructions = Dictionary(uniqueKeysWithValues: installed.compactMap { plugin in
                plugin.record?.reportInstruction.map { (plugin.name, $0) }
            })
        }
        let actions = plans.mapValues { plan -> [PluginProcessSpec] in
            if case .ready(let specs) = plan.verdict { specs } else { [] }
        }
        let catalog = PluginActionTools.fit(Dictionary(uniqueKeysWithValues: actions.map {
            ($0.key, Self.usable($0.value, plugin: $0.key))
        }))
        // 换动作表之前就清:新定义一换上 agent 就看得到,旧进程还要排空几秒。重起好了下面再清一次
        Set(previous.keys).union(plans.keys).filter { previous[$0]?.verdict != plans[$0]?.verdict }.forEach(forgetConsent)
        shared.board.withLock { $0.actions = catalog.kept }
        tellOmitted(catalog.omitted)
        await stopUnwanted()
        var running: [PluginService] = []
        /// 这一遍新起的、重起的
        var renewed: [String] = []
        for (name, plan) in plans {
            guard case .ready = plan.verdict else { continue }
            plan.secrets.forEach(parts.watch)
            guard let service = shared.board.withLock({ $0.services[name] }) else {
                running.append(launch(name))
                renewed.append(name)
                continue
            }
            if previous[name]?.verdict != plan.verdict || (isStopped(service) && reviving?.contains(name) != false) {
                await ledger.drain(name, limit: .seconds(3), restarting: true)
                forgetSandboxing(of: name)
                service.restart()
                renewed.append(name)
            }
            running.append(service)
        }
        for service in running { await service.settled() }
        // 重起好了才清:重起当口点的同意也是对旧的
        renewed.forEach(forgetConsent)
        guard !installed.isEmpty else { return nil }
        let unsandboxed = shared.board.withLock { Set($0.unsandboxed.map(\.plugin)) }
        let lines = installed.map { plugin in
            let plan = plans[plugin.name, default: PluginPlan(verdict: .off)]
            let line = plan.line(plugin.name, state: state(of: plugin.name))
                + (omitted[plugin.name].map { "(\(Self.omission(plugin.name, $0)))" } ?? "")
            let sandboxing = if case .ready = plan.verdict, unsandboxed.contains(plugin.name) { "(没套上沙箱)" } else { "" }
            return naming(plugin.name)(line + sandboxing)
        }
        return parts.redact("插件:" + lines.joined(separator: ";"))
    }

    /// 认可过的命令变了的:真的关上,提示一次(启动、/reload、更新后都走这里)。关不掉的还有 PluginPlan 挡着
    private func turningOffChanged(_ installed: [InstalledPlugin]) async -> [InstalledPlugin] {
        var turnedOff = false
        for plugin in installed where plugin.record?.enabled == true {
            guard let approved = plugin.record?.approved, let manifest = plugin.manifest, approved != manifest.fingerprint
            else { continue }
            do {
                try await store.setEnabled(false, for: plugin.name)
            } catch {
                parts.log("插件:\(plugin.name) 要跑的命令变了,但没关上:\(error.localizedDescription)")
                continue
            }
            turnedOff = true
            notice("插件「\(plugin.name)」要跑的命令变了,先关上了,到设置里看一眼再打开")
        }
        return turnedOff ? await store.installed() : installed
    }

    /// 给用户看的一行提示:原因里可能带着清单代进来的参数,先抹过密钥
    private var notice: @Sendable (String) -> Void {
        let (show, redact) = (parts.notice, parts.redact)
        return { show(redact($0)) }
    }

    /// 把这个插件的敏感参数值换成参数名;之后照常过 `redact` / `log` 里那层认密钥的
    nonisolated func naming(_ plugin: String) -> @Sendable (String) -> String {
        let shared = shared
        return { text in PluginRedaction.naming(text, shared.board.withLock { $0.sensitive[plugin] } ?? [:]) }
    }

    private func forgetSandboxing(of plugin: String) {
        shared.board.withLock { board in board.unsandboxed = board.unsandboxed.filter { $0.plugin != plugin } }
    }

    private var sandboxed: @Sendable (PluginProcessID, Bool) -> Void {
        let (shared, notice) = (shared, notice)
        return { process, applied in
            let name = process.plugin
            let first = shared.board.withLock { board in
                guard !applied else {
                    board.unsandboxed.remove(process)
                    return false
                }
                board.unsandboxed.insert(process)
                return board.warned.insert(name).inserted
            }
            if first { notice("插件「\(name)」没套上沙箱,照常运行:它能改 Vela 的配置,也能录音录屏") }
            shared.changes.send()
        }
    }

    /// 作者建议每次都问、或不允许的,这一版做不到照办:先不给 agent 用
    private static func usable(_ specs: [PluginProcessSpec], plugin: String) -> [PluginActionEntry] {
        specs.flatMap { spec in
            spec.actions.filter { $0.suggested != .ask && $0.suggested != .deny }
                .map { PluginActionEntry(process: PluginProcessID(plugin: plugin, service: spec.name), action: $0) }
        }
    }

    private func tellOmitted(_ now: [String: [String]]) {
        defer { omitted = now }
        guard !now.isEmpty, now != omitted else { return }
        notice(now.sorted { $0.key < $1.key }.map { Self.omission($0.key, $0.value) }.joined(separator: ";"))
    }

    static func omission(_ plugin: String, _ actions: [String]) -> String {
        "\(plugin) 的 \(actions.joined(separator: "、")) 说明太长,没给 agent"
    }

    private func isStopped(_ service: PluginService) -> Bool {
        if case .failed(let failure) = service.state { failure.retryAt == nil } else { false }
    }

    /// 关了、删了、现在起不了的:停稳了才丢
    private func stopUnwanted() async {
        await halt(shared.board.withLock { Array($0.services.keys) }.filter { name in
            if case .ready = plans[name]?.verdict { false } else { true }
        })
    }

    /// 停稳这几个(换代码、移除之前)
    func halt(_ names: [String]) async {
        for name in names {
            guard let service = shared.board.withLock({ $0.services[name] }) else { continue }
            forgetConsent(for: name)
            await ledger.drain(name, limit: .seconds(3))
            service.stop()
            await service.settled()
            shared.board.withLock { $0.services[name] = nil }
            forgetSandboxing(of: name)
            forgetConsent(for: name)
        }
    }

    private func launch(_ name: String) -> PluginService {
        let folder = parts.root.appendingPathComponent(name, isDirectory: true)
        let launcher = PluginLauncher(plugin: name, folder: folder, host: host(for: name))
        let (notice, naming, changes) = (notice, naming(name), shared.changes)
        let service = PluginService(
            launch: { [weak self] in try await self?.current(name) ?? .services([]) },
            connection: launcher,
            clock: parts.clock,
            onDisconnected: { [ledger] process in
                Task { await ledger.disconnected(PluginProcessID(plugin: name, service: process)) }
            },
            onChange: { state in
                changes.send()
                guard case .failed(let failure) = state, failure.retryAt == nil else { return }
                notice("插件「\(name)」停下了:\(naming(failure.reason))。改好后 /reload 再试")
            })
        shared.board.withLock { $0.services[name] = service }
        service.start()
        return service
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

    private func host(for plugin: String) -> PluginHost {
        let (log, redact, naming, logs) = (parts.log, parts.redact, naming(plugin), shared.logs)
        return PluginHost(
            home: parts.home, environment: parts.environment,
            endpoint: { [weak self] process in
                guard let self else { throw PluginLaunchError("Vela 正在退出") }
                return try await self.endpoint(for: process)
            },
            watch: parts.watch, unwatch: parts.unwatch,
            log: { line in
                let shown = redact(naming(line))
                logs.append(shown, to: plugin)
                log(shown)
            },
            notice: notice,
            leftovers: leftovers, processes: shared.processes,
            lost: { [ledger] process in Task { await ledger.lose(process) } },
            sandboxUsable: parts.sandboxUsable, sandboxed: sandboxed,
            repositories: { [shared] in shared.board.withLock { $0.repositories } })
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
            exchange: ledger,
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
    func listenerFailed() async {
        guard let listening, let old = try? await listening.value else { return }
        if (try? await old.source.start(port: old.port, onFailed: onListenerFailure)) != nil { return }
        parts.log("插件:/events 的端口 \(old.port) 拿不回来了,换一个,插件重起")
        old.source.stop()
        self.listening = nil
        shared.board.withLock { Array($0.services.values) }.forEach { $0.restart() }
    }
}

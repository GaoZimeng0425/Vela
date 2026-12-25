import Foundation
import Synchronization

/// 一个插件一个:里面一个循环(设计 c.1)。`start`、`stop`、`restart` 只记下「想要什么」就返回;
/// 循环每次做完一件事再看一眼最新的「想要」,开关连点只看最后一下。
public final class PluginService: Sendable {
    /// 外面想要的,加上还没处理的动静
    private struct Inbox {
        var running = false
        /// 加一 = 停掉在跑的、失败次数清零、按新的重起
        var generation = 0
        var events: [Event] = []
        var state: PluginState = .off
        var connected: Set<String> = []
        /// 每个进程现在是第几次拉起:动静按递进来那一刻记,旧进程的不算到新进程头上
        var instances: [String: Int] = [:]
        /// 递进来几回、处理到第几回:`settled` 靠它
        var requested = 0
        var handled = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private enum Event {
        case exited(service: String, instance: Int, reason: String)
        case signal(PluginSignal, service: String, instance: Int?)
    }

    /// 只在循环里读写
    private struct Machine {
        var generation = 0
        var specs: [PluginProcessSpec]?
        var supervisions: [String: PluginSupervision] = [:]
        var running: [String: any PluginRunning] = [:]
        /// 不用跑进程就定下来的状态:缺参数、起不了
        var verdict: PluginState?
        var instances = 0
        var timer: (deadline: Date, task: Task<Void, Never>)?
    }

    private let launch: @Sendable () async throws -> PluginLaunch
    private let connection: any PluginConnecting
    private let clock: any PluginClock
    private let onChange: @Sendable (PluginState) -> Void
    private let onDisconnected: @Sendable (String) -> Void
    private let inbox = Mutex(Inbox())
    private let pokes: AsyncStream<Void>.Continuation

    public init(launch: @escaping @Sendable () async throws -> PluginLaunch, connection: any PluginConnecting,
                clock: any PluginClock = SystemPluginClock(),
                onDisconnected: @escaping @Sendable (String) -> Void = { _ in },
                onChange: @escaping @Sendable (PluginState) -> Void = { _ in }) {
        self.launch = launch
        self.connection = connection
        self.clock = clock
        self.onChange = onChange
        self.onDisconnected = onDisconnected
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        pokes = continuation
        Task { [weak self] in
            var machine = Machine()
            for await _ in stream {
                guard let self else { break }
                await self.step(&machine)
            }
            machine.timer?.task.cancel()
        }
    }

    deinit {
        pokes.finish()
    }

    public var state: PluginState { inbox.withLock { $0.state } }

    /// 这个进程此刻接没接入
    public func isConnected(_ service: String) -> Bool {
        inbox.withLock { $0.connected.contains(service) }
    }

    public func start() {
        submit { $0.running = true }
    }

    public func stop() {
        submit { $0.running = false }
    }

    /// 改了定义、或停下了再试一次;关着的不因此打开
    public func restart() {
        submit { $0.generation += 1 }
    }

    public func note(_ signal: PluginSignal, service: String) {
        submit { $0.events.append(.signal(signal, service: service, instance: $0.instances[service])) }
    }

    /// 等到此前递进来的都处理完(要停的停稳了、要起的拉起了)
    public func settled() async {
        await withCheckedContinuation { continuation in
            let done = inbox.withLock { inbox in
                if inbox.handled >= inbox.requested { return true }
                inbox.waiters.append((inbox.requested, continuation))
                return false
            }
            if done { continuation.resume() }
        }
    }

    private func submit(_ change: (inout Inbox) -> Void) {
        inbox.withLock { inbox in
            change(&inbox)
            inbox.requested += 1
        }
        pokes.yield()
    }

    // MARK: - 循环

    private func step(_ machine: inout Machine) async {
        let (target, events) = inbox.withLock { inbox in
            defer { inbox.events = [] }
            return (inbox.requested, inbox.events)
        }
        for event in events { await apply(event, to: &machine) }
        await reconcile(&machine)
        publish(machine)
        arm(&machine)
        let ready = inbox.withLock { inbox in
            inbox.handled = target
            let ready = inbox.waiters.filter { $0.target <= target }
            inbox.waiters.removeAll { $0.target <= target }
            return ready
        }
        ready.forEach { $0.continuation.resume() }
    }

    private func apply(_ event: Event, to machine: inout Machine) async {
        switch event {
        case .signal(let signal, let service, let instance):
            guard machine.supervisions[service]?.instance == instance else { return }
            machine.supervisions[service]?.note(signal, at: clock.now())
        case .exited(let service, let instance, let reason):
            guard machine.supervisions[service]?.instance == instance else { return }
            machine.supervisions[service]?.failed(reason, at: clock.now())
            // 组长退了,它起的子孙还在
            await machine.running.removeValue(forKey: service)?.stop()
        }
    }

    private var want: (running: Bool, generation: Int) {
        inbox.withLock { ($0.running, $0.generation) }
    }

    private func reconcile(_ machine: inout Machine) async {
        let wanted = want
        if !wanted.running || wanted.generation != machine.generation {
            await stopAll(machine.running.values.map { $0 })
            machine.running = [:]
            machine.supervisions = [:]
            machine.specs = nil
            machine.verdict = nil
            machine.generation = wanted.generation
        }
        guard wanted.running, machine.verdict == nil else { return }
        if machine.specs == nil { await prepare(&machine) }
        for spec in machine.specs ?? [] {
            // 拉起要等一会儿,中途改了主意就不接着起了(下一圈收掉)
            guard want == wanted else { return }
            if machine.supervisions[spec.name, default: PluginSupervision()].isDue(clock.now()) {
                await spawn(spec, into: &machine)
            }
        }
        for name in Array(machine.supervisions.keys) { machine.supervisions[name]?.expire(at: clock.now()) }
    }

    private func prepare(_ machine: inout Machine) async {
        do {
            switch try await launch() {
            case .services(let specs): machine.specs = specs
            case .needsConfig(let missing): machine.verdict = .needsConfig(missing: missing)
            }
        } catch {
            let reason = (error as? PluginLaunchError)?.reason ?? error.localizedDescription
            machine.verdict = .failed(PluginFailure(reason: reason, retryAt: nil, attempt: 1))
        }
    }

    private func spawn(_ spec: PluginProcessSpec, into machine: inout Machine) async {
        machine.instances += 1
        let (name, instance) = (spec.name, machine.instances)
        inbox.withLock { $0.instances[name] = instance }
        do {
            let running = try await connection.spawn(spec) { [weak self] reason in
                self?.submit { $0.events.append(.exited(service: name, instance: instance, reason: reason)) }
            }
            machine.running[name] = running
            machine.supervisions[name, default: PluginSupervision()].launched(instance, at: clock.now())
        } catch {
            let reason = (error as? PluginLaunchError)?.reason ?? error.localizedDescription
            machine.supervisions[name, default: PluginSupervision()].failed("拉不起:" + reason, at: clock.now())
        }
    }

    private func stopAll(_ processes: [any PluginRunning]) async {
        await withTaskGroup(of: Void.self) { group in
            for process in processes { group.addTask { await process.stop() } }
        }
    }

    private func publish(_ machine: Machine) {
        let state: PluginState = if let verdict = machine.verdict {
            verdict
        } else if let specs = machine.specs, !specs.isEmpty {
            PluginSupervision.state(of: specs.map { ($0.name, machine.supervisions[$0.name] ?? PluginSupervision()) })
        } else {
            .off
        }
        let connected = Set(machine.supervisions.filter { $0.value.connected }.keys)
        let (changed, lost) = inbox.withLock { inbox in
            defer { (inbox.state, inbox.connected) = (state, connected) }
            return (inbox.state != state, inbox.connected.subtracting(connected))
        }
        lost.sorted().forEach(onDisconnected)
        if changed { onChange(state) }
    }

    private func arm(_ machine: inout Machine) {
        let next = machine.supervisions.values.compactMap(\.deadline).min()
        guard next != machine.timer?.deadline else { return }
        machine.timer?.task.cancel()
        machine.timer = next.map { deadline in
            let task = Task { [weak self, clock] in
                // 睡的是单调时钟、比的是墙钟,可能早醒:没到点接着睡,不然这个时刻再没人来看
                while !Task.isCancelled, clock.now() < deadline {
                    await clock.sleep(until: deadline)
                }
                guard !Task.isCancelled else { return }
                self?.submit { _ in }
            }
            return (deadline, task)
        }
    }
}

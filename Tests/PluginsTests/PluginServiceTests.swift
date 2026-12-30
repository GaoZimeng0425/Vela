import Foundation
import Synchronization
import Testing
import TestWaits
@testable import Plugins

/// 手拨的钟
private final class HandClock: PluginClock {
    private struct State {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var sleepers: [UUID: (Date, CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())

    func now() -> Date { state.withLock { $0.now } }

    func sleep(until deadline: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let due = state.withLock { state in
                    guard deadline > state.now, !Task.isCancelled else { return true }
                    state.sleepers[id] = (deadline, continuation)
                    return false
                }
                if due { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.1.resume()
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due = state.withLock { state in
            state.now += seconds
            let due = state.sleepers.filter { $0.value.0 <= state.now }
            due.keys.forEach { state.sleepers[$0] = nil }
            return due.values.map(\.1)
        }
        due.forEach { $0.resume() }
    }
}

/// 头一次睡会早醒(定时器按单调时钟走,能比墙钟早)
private final class EarlyClock: PluginClock {
    let hand = HandClock()
    private let early = Mutex(true)

    func now() -> Date { hand.now() }

    func sleep(until deadline: Date) async {
        let wakesEarly = early.withLock { early in
            defer { early = false }
            return early
        }
        if wakesEarly { return }
        await hand.sleep(until: deadline)
    }
}

private final class FakeConnection: PluginConnecting {
    struct Process: PluginRunning {
        let owner: FakeConnection
        let name: String
        func stop() async {
            await owner.log.withLock { $0.duringStop }?()
            owner.log.withLock { $0.stopped.append(name) }
        }
    }

    struct Log {
        var spawned: [String] = []
        var stopped: [String] = []
        var exits: [String: @Sendable (String) -> Void] = [:]
        var refusing = false
        var duringStop: (@Sendable () async -> Void)?
    }

    let log = Mutex(Log())

    func spawn(_ spec: PluginProcessSpec, onExit: @escaping @Sendable (String) -> Void) async throws -> any PluginRunning {
        try log.withLock { log in
            if log.refusing { throw PluginLaunchError("没有这个命令") }
            log.spawned.append(spec.name)
            log.exits[spec.name] = onExit
        }
        return Process(owner: self, name: spec.name)
    }

    var spawned: [String] { log.withLock { $0.spawned } }
    var stopped: [String] { log.withLock { $0.stopped } }
    func exit(_ name: String) { log.withLock { $0.exits[name] }?("退出码 1") }
}

private struct Rig {
    let clock = HandClock()
    let connection = FakeConnection()
    let service: PluginService

    init(_ names: [String] = ["watch"], launch: PluginLaunch? = nil) {
        let launch = launch ?? .services(names.map {
            PluginProcessSpec(name: $0, command: "/bin/sh", arguments: [], environment: [:], actions: [])
        })
        service = PluginService(launch: { launch }, connection: connection, clock: clock)
    }

    func started() async -> Rig {
        service.start()
        await service.settled()
        return self
    }

    /// 递一个动静,等处理完
    func note(_ signal: PluginSignal, _ name: String = "watch") async {
        service.note(signal, service: name)
        await service.settled()
    }

    func exit(_ name: String = "watch") async {
        connection.exit(name)
        await service.settled()
    }

    /// 钟拨过去,等定时器引出的那一圈走完
    func advance(_ seconds: TimeInterval) async {
        clock.advance(seconds)
        try? await Task.sleep(for: .milliseconds(30))
        await service.settled()
    }

    var failure: PluginFailure? {
        if case .failed(let failure) = service.state { failure } else { nil }
    }

    var isLaunched: Bool {
        if case .launched = service.state { true } else { false }
    }
}

@Suite("PluginService:启停与接入", .timeLimit(.minutes(5)))
struct PluginServiceTests {
    @Test("不来领的一直是还没接入")
    func neverPolls() async {
        let rig = await Rig().started()
        await rig.advance(3600)
        #expect(rig.isLaunched)
        #expect(rig.connection.spawned == ["watch"])
    }

    @Test("领过之后停 10 秒算断开;10 秒内又来领不算;进程不动")
    func disconnect() async {
        let rig = await Rig().started()
        await rig.note(.holding)
        #expect(rig.service.state == .connected(services: 1))
        await rig.note(.released)
        await rig.advance(9)
        await rig.note(.holding)
        await rig.advance(60)
        #expect(rig.service.state == .connected(services: 1))
        await rig.note(.released)
        await rig.advance(10)
        guard case .launched(_, let lostAt) = rig.service.state else {
            Issue.record("\(rig.service.state)")
            return
        }
        #expect(lostAt != nil)
        #expect(rig.connection.stopped.isEmpty)
        await rig.note(.holding)
        #expect(rig.service.state == .connected(services: 1))
    }

    @Test("只报事的报一件就算接入,之后不会自己断")
    func reportOnly() async {
        let rig = await Rig().started()
        await rig.note(.posted)
        await rig.advance(3600)
        #expect(rig.service.state == .connected(services: 1))
    }

    @Test("退了按 2、4、8、16 秒重起,10 分钟里第 5 次停下;restart 清零")
    func backoff() async {
        let rig = await Rig().started()
        for (attempt, delay) in [(1, 2.0), (2, 4), (3, 8), (4, 16)] {
            await rig.exit()
            #expect(rig.failure?.attempt == attempt)
            #expect(rig.failure?.retryAt == rig.clock.now().addingTimeInterval(delay))
            await rig.advance(delay - 1)
            #expect(rig.connection.spawned.count == attempt)
            await rig.advance(1)
            #expect(rig.connection.spawned.count == attempt + 1)
        }
        await rig.exit()
        #expect(rig.failure?.retryAt == nil && rig.failure?.attempt == 5)
        await rig.advance(3600)
        #expect(rig.connection.spawned.count == 5)
        rig.service.restart()
        await rig.service.settled()
        #expect(rig.connection.spawned.count == 6 && rig.isLaunched)
        await rig.exit()
        #expect(rig.failure?.attempt == 1)
    }

    @Test("连着 5 分钟没退没断,次数清零")
    func stableResets() async {
        let rig = await Rig().started()
        await rig.exit()
        await rig.advance(2)
        await rig.advance(300)
        await rig.exit()
        #expect(rig.failure?.attempt == 1)
    }

    @Test("定时器比墙钟早醒:接着睡到点,照样重起")
    func earlyWake() async {
        let clock = EarlyClock()
        let connection = FakeConnection()
        let spec = PluginProcessSpec(name: "watch", command: "/bin/sh", arguments: [], environment: [:], actions: [])
        let service = PluginService(launch: { .services([spec]) }, connection: connection, clock: clock)
        service.start()
        await service.settled()
        connection.exit("watch")
        await service.settled()
        try? await Task.sleep(for: .milliseconds(100))
        clock.hand.advance(2)
        #expect(await TestWaits.until { connection.spawned.count == 2 })
    }

    @Test("停旧进程那几秒里旧进程的动静,不算到新进程头上")
    func staleSignals() async {
        let rig = await Rig().started()
        let service = rig.service
        rig.connection.log.withLock { $0.duringStop = { service.note(.posted, service: "watch") } }
        rig.service.restart()
        await rig.service.settled()
        // 停的当中递进来的那一条排在下一圈,再等一次
        await rig.service.settled()
        #expect(rig.connection.spawned.count == 2)
        #expect(rig.isLaunched)
        await rig.note(.posted)
        #expect(rig.service.state == .connected(services: 1))
    }

    @Test("拉不起也照样退避")
    func spawnFails() async {
        let rig = Rig()
        rig.connection.log.withLock { $0.refusing = true }
        _ = await rig.started()
        #expect(rig.failure?.reason.contains("没有这个命令") == true && rig.failure?.retryAt != nil)
        rig.connection.log.withLock { $0.refusing = false }
        await rig.advance(2)
        #expect(rig.isLaunched)
    }

    @Test("开关连点只看最后一下;关了进程停掉、状态 off")
    func toggling() async {
        let rig = Rig()
        for _ in 0..<3 {
            rig.service.start()
            rig.service.stop()
        }
        rig.service.start()
        await rig.service.settled()
        #expect(rig.isLaunched)
        #expect(rig.connection.spawned.count - rig.connection.stopped.count == 1)
        rig.service.stop()
        await rig.service.settled()
        #expect(rig.service.state == .off)
        #expect(rig.connection.spawned.count == rig.connection.stopped.count)
        await rig.advance(3600)
        #expect(rig.connection.spawned.count == rig.connection.stopped.count)
    }

    @Test("缺参数、起不了:不拉进程,不重试")
    func verdicts() async {
        let missing = await Rig(launch: .needsConfig(["folder"])).started()
        #expect(missing.service.state == .needsConfig(missing: ["folder"]))
        #expect(missing.connection.spawned.isEmpty)
        let broken = PluginService(launch: { throw PluginLaunchError("找不到文件夹 /x") }, connection: FakeConnection())
        broken.start()
        await broken.settled()
        #expect(broken.state == .failed(PluginFailure(reason: "找不到文件夹 /x", retryAt: nil, attempt: 1)))
    }

    @Test("两个进程:都接入才算;一个退了报是哪个,重起它不动另一个;旧进程迟到的退出不算数")
    func twoServices() async {
        let rig = await Rig(["a", "b"]).started()
        await rig.note(.holding, "a")
        #expect(rig.isLaunched)
        await rig.note(.holding, "b")
        #expect(rig.service.state == .connected(services: 2))
        let stale = rig.connection.log.withLock { $0.exits["b"] }
        await rig.exit("b")
        #expect(rig.failure?.reason.hasPrefix("「b」") == true)
        // 组长退了,它起的子孙还要收
        #expect(rig.connection.stopped == ["b"])
        await rig.advance(2)
        #expect(rig.connection.spawned == ["a", "b", "b"])
        stale?("退出码 1")
        await rig.service.settled()
        #expect(rig.failure == nil && rig.connection.spawned.count == 3)
    }
}

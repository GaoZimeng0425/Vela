import Foundation
import Testing
import AgentCore
@testable import EventCore

/// EventCore 地基(ADR-0015 / spec §1.1):事件、日志、总线、令牌保险丝。
@Suite("EventCore")
struct EventCoreTests {
    /// 每个用例独占一个临时日志文件(并行安全);makeTempStore 形状的克隆已刻意避开:
    /// 跨测试 target 无法共享代码,这里保持最短内联形态。
    private static func freshLogFile(rotateBytes: Int = EventLog.defaultRotateBytes) -> EventLog {
        EventLog(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-eventcore-\(UUID().uuidString).jsonl"), rotateBytes: rotateBytes)
    }

    private func event(_ source: String = "test", _ type: String = "tick") -> VelaEvent {
        VelaEvent(source: source, type: type, fact: .object(["note": .string("hi")]))
    }

    /// 线程安全的事件收集器(断言用)。
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ item: String) { lock.withLock { items.append(item) } }
        var values: [String] { lock.withLock { items } }
        var isEmpty: Bool { lock.withLock { items.isEmpty } }
    }

    private func shortSleep() async throws {
        try await Task.sleep(for: .milliseconds(30))
    }

    // MARK: - VelaEvent

    @Test("VelaEvent Codable 往返")
    func eventCodable() throws {
        let e = VelaEvent(source: "timer", type: "tick", fact: .object(["n": .string(1.description)]), conversationID: "c1")
        let data = try JSONEncoder().encode(e)
        #expect(try JSONDecoder().decode(VelaEvent.self, from: data) == e)
    }

    // MARK: - EventLog

    @Test("EventLog 追加与读回一致")
    func logRoundTrip() {
        let log = Self.freshLogFile()
        let e = event()
        log.append(EventLogLine(event: e, routedTo: ["patrol"]))
        let lines = log.readAll()
        #expect(lines.count == 1)
        #expect(lines.first?.event == e)
        #expect(lines.first?.routedTo == ["patrol"])
    }

    @Test("EventLog 坏行跳过不崩")
    func logSkipsBadLines() throws {
        let log = Self.freshLogFile()
        log.append(EventLogLine(event: event(), routedTo: []))
        try Data("garbage\n".utf8).write(to: log.url, options: .atomic)
        log.append(EventLogLine(event: event(), routedTo: []))
        _ = log.readAll()  // 不抛即过;坏文件里可解码的行照常读出
    }

    @Test("EventLog 轮转:超阈值改名 .1,读回含两档")
    func logRotation() throws {
        let log = Self.freshLogFile(rotateBytes: 1024)
        let pad = String(repeating: "x", count: 512)
        log.append(EventLogLine(event: VelaEvent(source: "old", type: "tick"), routedTo: []))
        for i in 0..<8 {
            log.append(EventLogLine(event: VelaEvent(source: "big\(i)", type: "tick", fact: .object(["pad": .string(pad)])), routedTo: []))
        }
        let archived = log.url.appendingPathExtension("1")
        #expect(FileManager.default.fileExists(atPath: archived.path))
        let sources = log.readAll().map(\.event.source)
        #expect(sources.last == "big7")   // 当前档末行在
        #expect(sources.count >= 2)        // 两档都有内容(滚动轮转,最早行可被冲掉)
    }

    // MARK: - EventHub

    @Test("EventHub 订阅匹配者收到事件")
    func hubDeliversToSubscriber() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let stream = await hub.subscribe("patrol") { $0.source == "timer" }
        let recorder = Recorder()
        let task = Task {
            for await _ in stream { recorder.append("hit"); break }
        }
        try await shortSleep()
        await hub.receive(event("timer"))
        await task.value
        #expect(recorder.values == ["hit"])
        #expect(log.readAll().last?.routedTo == ["patrol"])
    }

    @Test("EventHub 去重:同 id 只记录一次")
    func hubDeduplicates() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let e = event("timer")
        await hub.receive(e)
        await hub.receive(e)  // 源重推
        let lines = log.readAll().filter { $0.event == e }
        #expect(lines.count == 1)
    }

    @Test("EventHub 无人认领=只记录不唤醒(routedTo 空)")
    func hubUnclaimedOnlyLogged() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        await hub.receive(event("nobody-cares"))
        let lines = log.readAll()
        #expect(lines.count == 1)
        #expect(lines.first?.routedTo == [])
    }

    @Test("EventHub 不匹配的事件不打扰订阅者")
    func hubSkipsNonMatching() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let stream = await hub.subscribe("patrol") { $0.source == "timer" }
        let recorder = Recorder()
        let task = Task {
            for await _ in stream { recorder.append("hit") }
        }
        try await shortSleep()
        await hub.receive(event("fswatch"))  // 不匹配
        try await shortSleep()
        #expect(recorder.isEmpty)
        task.cancel()
        _ = await task.result
        #expect(log.readAll().last?.routedTo == [])  // 日志记了,但没路由
    }

    // MARK: - HandToken

    @Test("HandToken 互斥:一持有者,他人排队")
    func tokenMutualExclusion() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        let recorder = Recorder()
        let waiter = Task { try await token.acquire(id: "b"); recorder.append("b-got") }
        try await shortSleep()
        let holder = await token.currentHolder
        #expect(holder == "a")
        #expect(recorder.isEmpty)
        await token.release(id: "a")
        _ = try await waiter.value
        #expect(recorder.values == ["b-got"])
    }

    @Test("HandToken 等待可取消:不留僵尸占位")
    func tokenCancellableWait() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        let waiter = Task { try await token.acquire(id: "b") }
        try await shortSleep()
        waiter.cancel()
        do {
            _ = try await waiter.value
            Issue.record("应抛取消")
        } catch is CancellationError {} catch HandToken.HandTokenError.cancelled {} catch {
            Issue.record("意外的错误类型")
        }
        await token.release(id: "a")
        let holder = await token.currentHolder
        #expect(holder == nil)  // b 出队了,没拿到也没占位
    }

    @Test("HandToken 语音插队最前")
    func tokenVoicePriority() async throws {
        let token = HandToken()
        try await token.acquire(id: "holder")
        let recorder = Recorder()
        let bg = Task {
            try await token.acquire(id: "bg", priority: .background)
            recorder.append("bg")
            await token.release(id: "bg")
        }
        try await shortSleep()
        let voice = Task {
            try await token.acquire(id: "voice", priority: .voice)
            recorder.append("voice")
            await token.release(id: "voice")
        }
        try await shortSleep()
        await token.release(id: "holder")
        _ = try? await bg.value
        _ = try? await voice.value
        #expect(recorder.values.first == "voice")
        #expect(recorder.values.count == 2)
    }
}

// MARK: - 源注册(attach)

extension EventCoreTests {
    /// 最小假源:start 后异步吐一个事实;stop 停。
    private struct OneShotSource: EventSource {
        let id = "oneshot"
        let event: VelaEvent
        private let stopped = LockFlag()
        func start(emitting sink: @escaping EventSink) async {
            let e = event
            Task {
                try? await Task.sleep(for: .milliseconds(20))
                guard !stopped.isSet else { return }
                await sink(e)
            }
        }
        func stop() async { stopped.set() }
    }

    private final class LockFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var isSet: Bool { lock.withLock { flag } }
        func set() { lock.withLock { flag = true } }
    }

    @Test("EventHub.attach:源产出经总线到订阅者(源→hub→订阅全管道)")
    func hubAttachDelivers() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let stream = await hub.subscribe("patrol") { $0.source == "oneshot" }
        let recorder = Recorder()
        let task = Task {
            for await _ in stream { recorder.append("hit"); break }
        }
        try await Task.sleep(for: .milliseconds(10))
        await hub.attach(OneShotSource(event: VelaEvent(source: "oneshot", type: "tick")))
        await task.value
        #expect(recorder.values == ["hit"])
        #expect(log.readAll().last?.routedTo == ["patrol"])
    }
}

import Foundation
import Testing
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

    private func event(_ id: String = UUID().uuidString, _ type: String = "test.tick") -> SourceEvent {
        SourceEvent(id: id, type: type, body: .object(["note": .string("hi")]))
    }

    /// 日志里的盖章事件(直接造日志行用)。
    private func stamped(_ id: String, source: String = "test", seq: Int = 1, body: JSON = .object([:])) -> SubscriberEvent {
        SubscriberEvent(SourceEvent(id: id, type: "test.tick", body: body), source: source, seq: seq, recordedAt: 0, hops: 0)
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

    // MARK: - 事件

    @Test("SubscriberEvent Codable 往返")
    func eventCodable() throws {
        let e = SubscriberEvent(
            SourceEvent(id: "issue-12:opened", type: "issue.opened", subject: "#12", summary: "新 issue",
                        body: .object(["n": .number(1)]), link: URL(string: "https://example.com/12")),
            source: "github", seq: 3, recordedAt: 100, hops: 1
        )
        let data = try JSONEncoder().encode(e)
        #expect(try JSONDecoder().decode(SubscriberEvent.self, from: data) == e)
    }

    // MARK: - EventLog

    @Test("EventLog 追加与读回一致")
    func logRoundTrip() {
        let log = Self.freshLogFile()
        let e = stamped("a")
        log.append(EventLogLine(event: e, routedTo: ["patrol"]))
        let lines = log.readAll()
        #expect(lines.count == 1)
        #expect(lines.first?.event == e)
        #expect(lines.first?.routedTo == ["patrol"])
    }

    @Test("EventLog 坏行跳过不崩")
    func logSkipsBadLines() throws {
        let log = Self.freshLogFile()
        log.append(EventLogLine(event: stamped("a"), routedTo: []))
        try Data("garbage\n".utf8).write(to: log.url, options: .atomic)
        log.append(EventLogLine(event: stamped("b"), routedTo: []))
        _ = log.readAll()  // 不抛即过;坏文件里可解码的行照常读出
    }

    @Test("EventLog 轮转:超阈值改名 .1,读回含两档")
    func logRotation() throws {
        let log = Self.freshLogFile(rotateBytes: 1024)
        let pad = String(repeating: "x", count: 512)
        log.append(EventLogLine(event: stamped("old"), routedTo: []))
        for i in 0..<8 {
            log.append(EventLogLine(event: stamped("big\(i)", body: .object(["pad": .string(pad)])), routedTo: []))
        }
        let archived = log.url.appendingPathExtension("1")
        #expect(FileManager.default.fileExists(atPath: archived.path))
        let sources = log.readAll().map(\.event.id)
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
        await hub.receive(event(), from: "timer")
        await task.value
        #expect(recorder.values == ["hit"])
        #expect(log.readAll().last?.routedTo == ["patrol"])
    }

    @Test("EventHub 去重:同 (来源, id) 只记录一次")
    func hubDeduplicates() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let e = event("issue-12:opened")
        #expect(await hub.receive(e, from: "github") != nil)
        #expect(await hub.receive(e, from: "github") == nil)  // 源重推
        #expect(log.readAll().count == 1)
    }

    @Test("EventHub 去重按来源区分:不同来源同 id 各记一次")
    func hubDedupPerSource() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        await hub.receive(event("12"), from: "github")
        await hub.receive(event("12"), from: "tracker")
        #expect(log.readAll().count == 2)
    }

    @Test("EventHub 重启后仍幂等,序号接着往下编")
    func hubDedupSurvivesRestart() async throws {
        let log = Self.freshLogFile()
        let first = EventHub(log: log)
        await first.receive(event("a"), from: "timer")
        await first.receive(event("b"), from: "timer")
        let restarted = EventHub(log: log)  // 同一份日志,模拟进程重启
        #expect(await restarted.receive(event("a"), from: "timer") == nil)
        let c = await restarted.receive(event("c"), from: "timer")
        #expect(c?.seq == 3)
    }

    @Test("EventHub 盖章:来源与序号由 hub 填,事件链深度按触发者 +1")
    func hubStamps() async throws {
        let hub = EventHub(log: Self.freshLogFile())
        let root = try #require(await hub.receive(event("r"), from: "timer"))
        let child = try #require(await hub.receive(event("c"), from: "agent", causedBy: root))
        #expect(root.source == "timer" && root.seq == 1 && root.hops == 0)
        #expect(child.source == "agent" && child.seq == 2 && child.hops == 1)
    }

    @Test("EventHub 事件链超过深度上限:只记录不派发")
    func hubStopsDeepChains() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let stream = await hub.subscribe("loop") { _ in true }
        var parent = try #require(await hub.receive(event("e0"), from: "agent"))
        for i in 1...(EventHub.maxHops + 1) {
            parent = try #require(await hub.receive(event("e\(i)"), from: "agent", causedBy: parent))
        }
        await hub.receive(event("end"), from: "agent")  // 哨兵:收到它说明前面的都已送达或被拦下
        var received: [String] = []
        for await e in stream {
            if e.id == "end" { break }
            received.append(e.id)
        }
        #expect(parent.hops == EventHub.maxHops + 1)
        #expect(received == (0...EventHub.maxHops).map { "e\($0)" })
        #expect(log.readAll().first { $0.event.id == "e\(EventHub.maxHops + 1)" }?.routedTo == [])
    }

    @Test("EventHub 无人认领=只记录不唤醒(routedTo 空)")
    func hubUnclaimedOnlyLogged() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        await hub.receive(event(), from: "nobody-cares")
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
        await hub.receive(event(), from: "fswatch")  // 不匹配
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
        let event: SourceEvent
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
        await hub.attach(OneShotSource(event: SourceEvent(id: "once", type: "test.tick")))
        await task.value
        #expect(recorder.values == ["hit"])
        #expect(log.readAll().last?.routedTo == ["patrol"])
    }

    // MARK: - 独立性

    /// 事件中心不依赖任何其他模块(ADR-0015):Sources/EventCore 下只许 import Foundation。
    /// 防的失败:有人为了借一个类型 import 业务模块,事件中心又耦合回去。
    @Test("EventCore 只 import Foundation")
    func standaloneImports() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("Sources/EventCore")
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        // 认得 @testable/@_exported 等属性、public/package/internal 等访问级别、import struct X.Y 等形式
        let importLine = /^(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)/
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let match = trimmed.firstMatch(of: importLine) else { continue }
                #expect(match.1 == "Foundation", "\(file.lastPathComponent): \(trimmed)")
            }
        }
        // Package.swift 里 EventCore target 不声明依赖
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(manifest.contains(#".target(name: "EventCore"),"#))
    }

    @Test("EventHub 写盘失败的事件不派发、不算收过")
    func hubSkipsUnloggedEvents() async throws {
        let log = Self.freshLogFile()
        let hub = EventHub(log: log)
        let bad = SourceEvent(id: "nan", type: "test.tick", body: .number(.nan))  // JSONEncoder 拒绝 NaN
        #expect(await hub.receive(bad, from: "timer") == nil)
        #expect(log.readAll().isEmpty)
        let good = await hub.receive(event("ok"), from: "timer")
        #expect(good?.seq == 1)  // 序号没被失败的那条占掉
    }

    @Test("EventLog 崩溃留下的半行不会粘住下一行")
    func logRepairsTornLine() throws {
        let log = Self.freshLogFile()
        log.append(EventLogLine(event: stamped("a"), routedTo: []))
        let handle = try FileHandle(forWritingTo: log.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"event":{"id":"torn""#.utf8))  // 模拟写到一半崩溃
        try handle.close()
        log.append(EventLogLine(event: stamped("b", seq: 2), routedTo: []))
        #expect(log.readAll().map(\.event.id) == ["a", "b"])
    }

    @Test("EventHub 同 agentID 重新订阅:新订阅照常收到事件")
    func hubResubscribeKeepsNewStream() async throws {
        let hub = EventHub(log: Self.freshLogFile())
        _ = await hub.subscribe("patrol") { _ in true }
        let stream = await hub.subscribe("patrol") { _ in true }  // 替换旧流
        try await shortSleep()  // 让旧流的终止回调跑完
        await hub.receive(event("x"), from: "timer")
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next()?.id == "x")
    }
}

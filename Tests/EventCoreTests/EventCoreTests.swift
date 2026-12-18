import Foundation
import Testing
import TestWaits
@testable import EventCore

/// 等令牌的排队状况满足条件:实现退化(不再叫醒观测方)时到点记一条失败(记在调用处),不再挂住
private func waitUntilQueued(_ token: HandToken, sourceLocation: SourceLocation = #_sourceLocation,
                             _ condition: @escaping @Sendable ([String]) -> Bool) async {
    _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await token.waitForQueue(condition) }
}

/// EventCore 地基(ADR-0015 / ADR-0023):事件、令牌保险丝、源注册、独立性。
/// 日志库、路由表、hub 投递的用例在同目录其他文件里。
@Suite("EventCore", .timeLimit(.minutes(1)))
struct EventCoreTests {
    /// 线程安全的事件收集器(断言用)。
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ item: String) { lock.withLock { items.append(item) } }
        var values: [String] { lock.withLock { items } }
        var isEmpty: Bool { lock.withLock { items.isEmpty } }
    }

    // MARK: - 事件

    @Test("SubscriberEvent Codable 往返(含 rootSeq)")
    func eventCodable() throws {
        let e = SubscriberEvent(
            SourceEvent(id: "issue-12:opened", type: "issue.opened", subject: "#12", summary: "新 issue",
                        body: .object(["n": .number(1)]), link: URL(string: "https://example.com/12")),
            source: "github", seq: 3, recordedAt: 100, hops: 1, rootSeq: 2
        )
        let data = try JSONEncoder().encode(e)
        #expect(try JSONDecoder().decode(SubscriberEvent.self, from: data) == e)
    }

    // MARK: - HandToken

    @Test("HandToken 互斥:一持有者,他人排队")
    func tokenMutualExclusion() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        let recorder = Recorder()
        let waiter = Task { try await token.acquire(id: "b"); recorder.append("b-got") }
        await waitUntilQueued(token) { $0 == ["b"] }  // b 已在排队:没拿到号是被挡住,不是还没来
        let holder = await token.currentHolder
        #expect(holder == "a")
        #expect(recorder.isEmpty)
        await token.release(id: "a")
        _ = try await TestWaits.result(waiter)
        #expect(recorder.values == ["b-got"])
    }

    @Test("HandToken 等待可取消:不留僵尸占位")
    func tokenCancellableWait() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        let waiter = Task { try await token.acquire(id: "b") }
        await waitUntilQueued(token) { $0 == ["b"] }  // 在排队中取消(不是还没入队就取消)
        waiter.cancel()
        do {
            _ = try await TestWaits.result(waiter)
            Issue.record("应抛取消")
        } catch HandToken.HandTokenError.cancelled {} catch {
            Issue.record("意外的错误类型:应是排队中被取消")
        }
        #expect(await token.queuedIDs.isEmpty)  // 取消即出队
        await token.release(id: "a")
        let holder = await token.currentHolder
        #expect(holder == nil)  // b 出队了,没拿到也没占位
    }

    @Test("HandToken 取消先于入队:不挂、得 cancelled、不排队也不占位")
    func tokenCancelledBeforeEnqueue() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        // 进 acquire 之前任务就已取消:取消处理器在入队之前跑
        let queued = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await token.acquire(id: "b")
        }
        await #expect(throws: HandToken.HandTokenError.cancelled) { try await TestWaits.result(queued) }
        #expect(await token.queuedIDs.isEmpty)
        #expect(await token.currentHolder == "a")

        // 令牌空着时同样:已取消的调用方不拿号
        await token.release(id: "a")
        let free = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await token.acquire(id: "c")
        }
        await #expect(throws: HandToken.HandTokenError.cancelled) { try await TestWaits.result(free) }
        #expect(await token.currentHolder == nil)
    }

    @Test("HandToken 迟到的取消按那次排队的凭据出队,不误伤同 id 的下一次排队")
    func tokenLateCancelSparesNextQueue() async throws {
        let token = HandToken()
        try await token.acquire(id: "a")
        let first = Task { try await token.acquire(id: "b") }
        await waitUntilQueued(token) { $0 == ["b"] }
        let firstTicket = try #require(await token.queuedTickets.first)
        await token.release(id: "a")
        try await TestWaits.result(first)  // 第一次排队的 b 拿到号
        await token.release(id: "b")

        try await token.acquire(id: "a")
        let second = Task { try await token.acquire(id: "b") }
        await waitUntilQueued(token) { $0 == ["b"] }
        await token.cancelWaiter(ticket: firstTicket)  // 第一次排队的取消迟到了:那次早已拿到号
        #expect(await token.queuedIDs == ["b"])  // 第二次排队还在
        await token.release(id: "a")
        try await TestWaits.result(second)
        #expect(await token.currentHolder == "b")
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
        await waitUntilQueued(token) { $0 == ["bg"] }
        let voice = Task {
            try await token.acquire(id: "voice", priority: .voice)
            recorder.append("voice")
            await token.release(id: "voice")
        }
        await waitUntilQueued(token) { $0 == ["voice", "bg"] }  // 后来的 voice 排到了 bg 前面
        await token.release(id: "holder")
        _ = try? await TestWaits.result(bg)
        _ = try? await TestWaits.result(voice)
        #expect(recorder.values.first == "voice")
        #expect(recorder.values.count == 2)
    }
}

// MARK: - 源注册(attach)

extension EventCoreTests {
    /// 最小假源:start 后异步吐一个事实;stop 停。
    private struct OneShotSource: Source {
        let id = "oneshot"
        let event: SourceEvent
        private let stopped = LockFlag()
        func start(emitting sink: @escaping EventSink) async {
            let e = event
            Task {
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

    @Test("EventHub.attach:源产出经总线投给节点,来源盖源 id")
    func hubAttachDelivers() async throws {
        let store = EventStore.inMemory()
        let table = RouteTable(nodes: ["patrol": NodeDeclaration(consumes: ["test.tick"])],
                               routes: [Route(from: "test.tick", to: "patrol", source: "oneshot")])
        let hub = EventHub(store: store, routes: table)
        let node = RecordingNode("patrol")
        await hub.connect(node)
        await hub.attach(OneShotSource(event: SourceEvent(id: "once", type: "test.tick")))
        await until { node.handled.count == 1 }
        #expect(node.handled.first?.source == "oneshot")
    }

    // MARK: - 独立性

    /// 事件中心不依赖任何其他模块(ADR-0015,ADR-0023 第 10 节修订):Sources/EventCore 下只许
    /// import Foundation 与 GRDB(日志库)。防的失败:有人为了借一个类型 import 业务模块,事件中心又耦合回去。
    @Test("EventCore 只 import Foundation 与 GRDB")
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
        let allowed: Set<Substring> = ["Foundation", "GRDB"]
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let match = trimmed.firstMatch(of: importLine) else { continue }
                #expect(allowed.contains(match.1), "\(file.lastPathComponent): \(trimmed)")
            }
        }
        // Package.swift 里 EventCore target 只声明 GRDB 一个依赖
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(manifest.contains(#".target(name: "EventCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),"#))
    }
}

import Foundation
import Testing
import TestWaits
@testable import EventCore

/// 每个用例独占一个临时文件(并行安全)
func tempURL(_ ext: String = "sqlite") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("vela-eventcore-\(UUID().uuidString).\(ext)")
}

func sourceEvent(_ id: String = UUID().uuidString, _ type: String = "test.tick", body: JSON = .object(["note": .string("hi")])) -> SourceEvent {
    SourceEvent(id: id, type: type, body: body)
}

/// 测试里「有东西变了」的信号:测试节点处理、问题回调、闸门打开、回报落地都推一次;
/// 等待方每来一次信号重查条件(见 `until`)。进程内共用一个:并行的用例互相叫醒只多查几次,不影响结论
final class TestPulse: @unchecked Sendable {
    static let shared = TestPulse()
    private let lock = NSLock()
    private var generation = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            generation += 1
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume() }
    }

    var current: Int { lock.withLock { generation } }

    /// 等到信号代数超过 `seen`(已超过则立即返回)
    func wait(after seen: Int) async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if generation > seen { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}

/// 等到条件成立:先查一次,不成立就等下一个信号再查。等信号这一步最多等 `TestWaits.standardLimit`——
/// 实现退化(信号永远不来)时到点记一条失败(记在调用处)并返回,不再挂住(原来的等待不设期限,
/// 靠套件的时限兜底,而套件时限收不回不响应取消的等待)。
/// 传了日志库就同时把它的写入通知(`changes()`)当信号:投递状态(已取 / 出错)在节点返回之后才写
func until(_ store: EventStore? = nil, _ condition: () async throws -> Bool,
           sourceLocation: SourceLocation = #_sourceLocation) async rethrows {
    let pulse = TestPulse.shared
    let forwarding = store.map { store in
        let changes = store.changes()  // 先订阅再查条件:查完之后的写入一定叫得醒
        return Task { for await _ in changes { pulse.fire() } }
    }
    defer { forwarding?.cancel() }
    while true {
        let seen = pulse.current
        if try await condition() { return }
        // 等下一个信号最多等一段;等不到就到点报红并返回(调用处随后的断言会红,是预期)
        guard (await TestWaits.bounded(sourceLocation: sourceLocation) { await pulse.wait(after: seen) }) != nil else { return }
    }
}

/// 收集问题回调
final class ProblemSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EventCoreProblem] = []
    var handler: EventHub.ProblemHandler {
        { [self] problem in
            lock.withLock { items.append(problem) }
            TestPulse.shared.fire()
        }
    }
    var all: [EventCoreProblem] { lock.withLock { items } }
    var errors: [EventCoreProblem] { all.filter { $0.severity == .error } }
    var warnings: [EventCoreProblem] { all.filter { $0.severity == .warning } }
}

/// 测试节点:记下处理过的事件,行为可定制(抛错、产出、挂起)
final class RecordingNode: EventNode, @unchecked Sendable {
    typealias Behavior = @Sendable (SubscriberEvent, EmitHandle) async throws -> Void
    let id: String
    private let behavior: Behavior
    private let lock = NSLock()
    private var items: [SubscriberEvent] = []

    init(_ id: String, behavior: @escaping Behavior = { _, _ in }) {
        self.id = id
        self.behavior = behavior
    }

    var handled: [SubscriberEvent] { lock.withLock { items } }

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        lock.withLock { items.append(event) }
        TestPulse.shared.fire()
        defer { TestPulse.shared.fire() }
        try await behavior(event, emit)
    }
}

/// 一次性闸门:open 之前等待者一直等(不理会取消)
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOpen: Bool { opened }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
        TestPulse.shared.fire()
    }

    func waitIgnoringCancellation() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// 记录同时在 handle 里的数量峰值
final class ConcurrencyMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var maximum = 0
    func enter() { lock.withLock { current += 1; maximum = max(maximum, current) } }
    func leave() { lock.withLock { current -= 1 } }
    var peak: Int { lock.withLock { maximum } }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

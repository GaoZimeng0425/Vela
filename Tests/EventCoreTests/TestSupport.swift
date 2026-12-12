import Foundation
@testable import EventCore

/// 每个用例独占一个临时文件(并行安全)
func tempURL(_ ext: String = "sqlite") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("vela-eventcore-\(UUID().uuidString).\(ext)")
}

func sourceEvent(_ id: String = UUID().uuidString, _ type: String = "test.tick", body: JSON = .object(["note": .string("hi")])) -> SourceEvent {
    SourceEvent(id: id, type: type, body: body)
}

/// 轮询直到条件成立或超时(异步投递的断言用)
func eventually(timeout: Duration = .seconds(5), _ condition: @Sendable () async throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return try await condition()
}

/// 收集问题回调
final class ProblemSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EventCoreProblem] = []
    var handler: EventHub.ProblemHandler { { [self] problem in lock.withLock { items.append(problem) } } }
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

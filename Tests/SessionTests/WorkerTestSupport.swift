import Combine
import Foundation
import Testing
import AgentCore
@testable import Session

/// 干活 Agent 测试用的假模型:按剧本逐次回复(超出剧本重复最后一条);指定的第几次请求先挂住,
/// 等 `release(_:)` 放开再回——用来在「模型回话中」插进捎话或停止。挂住期间被取消就以取消收尾。
/// 挂住与「等问到第几次」都靠 continuation,不轮询、不看墙钟
final class ControlledModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private let replies: [AssistantMessage]
    private let holds: Set<Int>
    private var released: Set<Int> = []
    private var holding: [Int: CheckedContinuation<Void, Never>] = [:]
    private var seen: [ModelRequest] = []
    private var countWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(_ replies: [AssistantMessage], holding holds: Set<Int> = []) {
        self.replies = replies
        self.holds = holds
    }

    var requests: [ModelRequest] { lock.withLock { seen } }

    func release(_ call: Int) {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released.insert(call)
            return holding.removeValue(forKey: call)
        }
        waiting?.resume()
    }

    /// 等到模型被问过至少 `count` 次
    func waitForRequests(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if seen.count >= count { return true }
                countWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let (n, reply, reached) = lock.withLock { () -> (Int, AssistantMessage, [CheckedContinuation<Void, Never>]) in
            seen.append(request)
            let n = seen.count
            let reached = countWaiters.filter { $0.count <= n }.map(\.continuation)
            countWaiters.removeAll { $0.count <= n }
            return (n, replies[min(n, replies.count) - 1], reached)
        }
        reached.forEach { $0.resume() }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if holds.contains(n) { await self.hold(n) }
                    try Task.checkCancellation()
                    continuation.yield(.done(reply))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 挂住第 n 次请求,直到 release(n) 或被取消
    private func hold(_ n: Int) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let go = lock.withLock { () -> Bool in
                    if released.contains(n) || Task.isCancelled { return true }
                    holding[n] = continuation
                    return false
                }
                if go { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { holding.removeValue(forKey: n) }?.resume()
        }
    }

    static func call(_ name: String, _ args: [String: String] = [:], id: String = UUID().uuidString) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: name, args: args)])
    }

    static func say(_ text: String) -> AssistantMessage { AssistantMessage(text: text, calls: []) }
}

/// 记下调用的假执行工具(目录里有几样常见工具,一律成功)。模型调的工具得在目录里——目录外的调用到不了执行器
final class FakeWorkerTools: ToolExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ToolCall] = []
    let specs: [ToolSpec]

    init(names: [String] = ["click", "type_text", "run_script"]) {
        specs = names.map { ToolSpec(name: $0, description: $0, parameters: []) }
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        lock.withLock { calls.append(call) }
        return .success("\(call.name) 完成\n第二行不进进度")
    }

    var executed: [String] { lock.withLock { calls.map(\.name) } }
}

struct BlankScreenSensor: Sensing {
    func observe() async -> Observation { Observation(text: "【屏幕观察】空白") }
}

/// 等一个发布者发出满足条件的值:订阅时先收到当前值,之后每变一次收一次。只喂在主线程发值的发布者
/// (`@Published` 的投影等)——sink 的回调直接写 `satisfied`,这里在主线程上读。
/// 最多等 `limit`,到点没等到记一处失败、返回——实现退化时等不到,当场报红而不是挂死。
/// 上限得由等的一方自己带:套件的 timeLimit 到点只是取消测试这个任务,而等一个不来的值、
/// 等一个不收尾的任务(settled)都不响应取消,timeLimit 收不回来;被取消时同样立刻报红返回,理由见函数体里的注释。
@MainActor
func firstValue<P: Publisher>(of publisher: P, where condition: @escaping (P.Output) -> Bool, within limit: Duration = .seconds(5),
                              sourceLocation: SourceLocation = #_sourceLocation) async
where P.Failure == Never, P.Output: Sendable {
    var satisfied = false
    let watch = publisher.sink { if condition($0) { satisfied = true } }
    defer { watch.cancel() }
    let deadline = ContinuousClock.now + limit
    while !satisfied {
        if Task.isCancelled {
            // 套件时限到点取消了测试:那之后 Task.sleep 不再挂起,不在这里走就会空转到上限、占着主线程
            Issue.record("测试被取消,不再等满足条件的值", sourceLocation: sourceLocation)
            return
        }
        if ContinuousClock.now >= deadline {
            Issue.record("等了 \(limit) 没等到满足条件的值", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// 等放行的那个任务出结果,最多等 `limit`;到点没结果:取消它、记一处失败、交回 nil——
/// 实现退化时(没人放行、点了没反应、超时不起作用)当场报红而不是挂死。
/// 不直接等 `task.value`:那个任务连取消都不收尾时,这里照样到点就走;测试自己被取消时也立刻报红返回
@MainActor
func settled<V: Sendable>(_ task: Task<V, Never>, within limit: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation) async -> V? {
    let slot = Slot<V>()
    let watcher = Task { @MainActor in
        slot.value = await task.value
        slot.filled = true
    }
    defer { watcher.cancel() }
    let deadline = ContinuousClock.now + limit
    while !slot.filled {
        if Task.isCancelled {
            // 同 firstValue:被取消后 Task.sleep 不再挂起,不在这里走就会空转到上限、占着主线程
            task.cancel()
            Issue.record("测试被取消,不再等放行的结果", sourceLocation: sourceLocation)
            return nil
        }
        if ContinuousClock.now >= deadline {
            task.cancel()
            Issue.record("等了 \(limit) 放行还没出结果", sourceLocation: sourceLocation)
            return nil
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return slot.value
}

/// 放行的结果:等结果的任务写进来,settled 只看这里、不等它
@MainActor
private final class Slot<V> {
    var value: V?
    var filled = false
}

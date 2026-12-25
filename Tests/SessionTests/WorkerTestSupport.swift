import AgentCore
import Foundation
import Testing
import TestWaits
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

    /// 等到模型被问过至少 `count` 次。最多等一小会儿:模型一直不被问时当场报红,而不是挂死
    func waitForRequests(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.waitUntilAsked(count) }
    }

    private func waitUntilAsked(_ count: Int) async {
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
    func observe() async -> Observation {
        TaskTarget.current?.note(pid: 1, name: "测试应用") // 与真传感器一样:观察过就认下目标
        return Observation(text: "【屏幕观察】空白")
    }
}

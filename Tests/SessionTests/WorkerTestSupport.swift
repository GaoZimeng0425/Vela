import Foundation
import AgentCore
@testable import Session

/// 干活 Agent 测试用的假模型:按剧本逐次回复(超出剧本重复最后一条);指定的第几次请求先挂住,
/// 等 `release(_:)` 放开再回——用来在「模型回话中」插进捎话或停止。挂住期间被取消就以取消收尾。
final class ControlledModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private let replies: [AssistantMessage]
    private let holds: Set<Int>
    private var released: Set<Int> = []
    private var seen: [ModelRequest] = []

    init(_ replies: [AssistantMessage], holding holds: Set<Int> = []) {
        self.replies = replies
        self.holds = holds
    }

    var requests: [ModelRequest] { lock.withLock { seen } }

    func release(_ call: Int) { lock.withLock { _ = released.insert(call) } }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let (n, reply) = lock.withLock { () -> (Int, AssistantMessage) in
            seen.append(request)
            let n = seen.count
            return (n, replies[min(n, replies.count) - 1])
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    while holds.contains(n), !lock.withLock({ released.contains(n) }) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    continuation.yield(.done(reply))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func call(_ name: String, _ args: [String: String] = [:], id: String = UUID().uuidString) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: name, args: args)])
    }

    static func say(_ text: String) -> AssistantMessage { AssistantMessage(text: text, calls: []) }
}

/// 记下调用的假执行工具(目录里有几样常见工具,一律成功)
final class FakeWorkerTools: ToolExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ToolCall] = []
    let specs = ["click", "type_text", "run_script"].map { ToolSpec(name: $0, description: $0, parameters: []) }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        lock.withLock { calls.append(call) }
        return .success("\(call.name) 完成\n第二行不进进度")
    }

    var executed: [String] { lock.withLock { calls.map(\.name) } }
}

struct BlankScreenSensor: Sensing {
    func observe() async -> Observation { Observation(text: "【屏幕观察】空白") }
}

/// 等条件成立(异步事件落地)
@MainActor
func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

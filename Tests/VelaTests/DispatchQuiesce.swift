import EventCore
import Testing
import TestWaits
@testable import Vela

/// 等到停干净(没有任务还开着、没有话和结果在路上、投递都取走了、模型没有新请求),最多 `TestWaits.standardLimit`;到上限记一笔停在哪
@MainActor
func quiesce(_ pool: WorkerAgentPool, _ store: EventStore, requests: () -> Int, _ label: String = "",
             sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + TestWaits.standardLimit
    var seen = -1
    while true {
        await pool.drainEmits()
        let left = leftover(pool, store)
        if left.isEmpty, seen == requests() { return }
        seen = requests()
        guard ContinuousClock.now < deadline else {
            Issue.record("等了 \(TestWaits.standardLimit) 还没停干净 \(label):\(left.isEmpty ? "模型还在收请求" : left)", sourceLocation: sourceLocation)
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
private func leftover(_ pool: WorkerAgentPool, _ store: EventStore) -> String {
    let tree = pool.delegations
    let pending = BuiltinRoutes.workerKinds.flatMap { (try? store.deliveries(for: $0, states: [.pending])) ?? [] }.map(\.seq)
    let parts: [(String, [String])] = [
        ("在跑", Array(pool.running.keys)), ("排队", pool.waiting.map(\.task.taskID)), ("在等", Array(pool.suspended.keys)),
        ("在重开", Array(pool.reviving.keys)), ("派活没送到", Array(tree.unarrived)), ("捎话在路上", Array(tree.noticesInTransit.keys)),
        ("别家的话在路上", Array(tree.peerNoticesInTransit.keys)), ("结果在路上", Array(tree.resultsInTransit.keys)),
        ("投递没取走", pending.map(String.init)),
    ]
    return parts.filter { !$0.1.isEmpty }.map { "\($0.0) \($0.1.sorted())" }.joined(separator: ";")
}

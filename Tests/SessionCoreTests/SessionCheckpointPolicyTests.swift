import Foundation
import Testing
@testable import SessionCore

// 检查点策略:三个入口各接一次 store 的 flush;flush 抛错就抛错,调用方不得往下走(fail-closed)。

@Suite("检查点策略", .timeLimit(.minutes(1)))
struct SessionCheckpointPolicyTests {
    struct Boom: Error {}

    @Test("三个入口都触发一次 flush:模型请求之前、顶层工具之前、下一次请求边界")
    func entriesFlush() async throws {
        let store = SessionStore()
        let session = try store.create("s")
        let trail = Trail()
        _ = store.addFlushHandler { log in
            trail.note(log.id)
        }
        let policy = SessionCheckpointPolicy(store: store)
        try await policy.beforeModelRequest(session)
        try await policy.beforeTopLevelToolExecution(session)
        try await policy.atNextRequestBoundary(session)
        #expect(trail.all == ["s", "s", "s"])
    }

    @Test("flush 抛错时入口抛错:检查点排不出去就不得往下走")
    func entriesFailClosed() async throws {
        let store = SessionStore()
        let session = try store.create("s")
        _ = store.addFlushHandler { _ in
            throw Boom()
        }
        let policy = SessionCheckpointPolicy(store: store)
        await #expect(throws: Boom.self) { try await policy.beforeModelRequest(session) }
        await #expect(throws: Boom.self) { try await policy.beforeTopLevelToolExecution(session) }
        await #expect(throws: Boom.self) { try await policy.atNextRequestBoundary(session) }
    }

    @Test("入口接在真实后端上:追加的事件经检查点落盘")
    func entriesPersistThroughBackend() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-session-checkpoint-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try JSONLSessionPersistence(root: root)
        let store = SessionStore()
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let session = try store.create("cp")
        try appendUser(session, text: "检查点之前追加")
        // 模型请求之前的那次检查点把日志排空落盘。
        let policy = SessionCheckpointPolicy(store: store)
        try await policy.beforeModelRequest(session)
        let reborn = try JSONLSessionPersistence(root: root)
        let reader = try await reborn.open("cp", access: .read)
        #expect(try await reader.read() == session.snapshotEvents())
        try await reader.close()
        store.remove("cp")
        await waitUntilClosed(binding, "cp")
    }
}

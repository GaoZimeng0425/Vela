import AgentCore
import EventCore
import Foundation
import SecretVault
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 按任务号分别排脚本的模型:两件任务并发时,谁先问都拿到自己的那一句
final class TaskScriptModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [String: [AssistantMessage?]] = [:]
    private var holds: Set<String> = []
    private var released: Set<String> = []
    private var holding: [String: CheckedContinuation<Void, Never>] = [:]
    private var seen: [String: [ModelRequest]] = [:]
    var onRequest: (@Sendable () -> Void)?

    /// nil = 这一次请求报错;超出脚本的沿用最后一句
    func script(_ task: String, _ replies: [AssistantMessage?], holding held: [Int] = []) {
        lock.withLock {
            scripts[task] = replies
            holds.formUnion(held.map { "\(task)#\($0)" })
        }
    }

    /// 全部任务一共问了几次
    var count: Int { lock.withLock { seen.values.reduce(0) { $0 + $1.count } } }

    func requests(_ task: String) -> [ModelRequest] { lock.withLock { seen[task] ?? [] } }

    /// 第 n 次请求里读得到的全部 user 条目
    func heard(_ task: String, _ n: Int) -> String {
        let all = requests(task)
        guard all.count >= n else { return "" }
        return all[n - 1].items.compactMap { item -> String? in if case .user(let text) = item { text } else { nil } }
            .joined(separator: "\n")
    }

    func results(_ task: String) -> [ToolResult] {
        (requests(task).last?.items ?? []).compactMap { item -> ToolResult? in
            if case .toolResult(_, _, let result) = item { result } else { nil }
        }
    }

    func release(_ task: String, _ n: Int) {
        let key = "\(task)#\(n)"
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released.insert(key)
            return holding.removeValue(forKey: key)
        }
        waiting?.resume()
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let opening = request.items.lazy.compactMap { item -> String? in if case .user(let text) = item { text } else { nil } }
            .first { $0.hasPrefix("〔任务 ") } ?? ""
        let task = String(opening.dropFirst(4).prefix { $0 != " " })
        let (key, reply, held) = lock.withLock { () -> (String, AssistantMessage?, Bool) in
            seen[task, default: []].append(request)
            let n = seen[task]?.count ?? 0
            let replies = scripts[task] ?? [AssistantMessage(text: "好")]
            return ("\(task)#\(n)", replies[min(n, replies.count) - 1], holds.contains("\(task)#\(n)"))
        }
        onRequest?()
        return AsyncThrowingStream { continuation in
            let running = Task {
                do {
                    if held { await self.hold(key) }
                    try Task.checkCancellation()
                    guard let reply else { throw ScriptedFailure() }
                    continuation.yield(.done(reply))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in running.cancel() }
        }
    }

    private struct ScriptedFailure: Error {}

    private func hold(_ key: String) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let go = lock.withLock { () -> Bool in
                    if released.contains(key) || Task.isCancelled { return true }
                    holding[key] = continuation
                    return false
                }
                if go { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { holding.removeValue(forKey: key) }?.resume()
        }
    }
}

/// 把异步的某一步停住,等测试放行
@MainActor
final class DispatchLatch {
    private var waiter: CheckedContinuation<Void, Never>?
    private var opened = false
    private(set) var arrived = false
    var onArrive: (() -> Void)?

    func wait() async {
        arrived = true
        onArrive?()
        if opened { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}

/// 派活测试的一套环境:子任务号按 c1、c2 发
@MainActor
struct DispatchRig {
    let rig: WorkerAgentPoolTests.Rig
    let model: TaskScriptModel

    /// helper 不占屏幕、可以并发,用来排出「派活方还在跑,子任务同时跑」
    static func helper(concurrent: Int) -> AgentProfile {
        AgentProfile(id: "writer", summary: "帮手", systemPrompt: "帮手", observesScreen: false, usesScreen: false,
                     maxConcurrent: concurrent)
    }

    static func make(_ model: TaskScriptModel, routes: RouteTable = BuiltinRoutes.testTable, store: EventStore? = nil,
                     boundary: Int? = nil, sessions: AgentSessions? = nil,
                     masker: SecretMasker? = nil,
                     helperConcurrent: Int = 30,
                     afterRunReturned: (@MainActor (String) async -> Void)? = nil,
                     gate: (@MainActor (WorkerAgentRunner.GatePoint, String) async -> Void)? = nil,
                     permissions: PermissionState? = nil) async throws -> DispatchRig {
        let rig = await WorkerAgentPoolTests().makeRig(
            WorkerAgentPoolTests.Model([]), routes: routes, store: store, boundary: boundary,
            profiles: [AgentProfile.desktop, helper(concurrent: helperConcurrent)], sessions: try sessions ?? freshSessions(),
            afterRunReturned: afterRunReturned,
            gate: gate, wrap: { _ -> any LanguageModel in
                if let masker { return MaskingModel(inner: model, masker: masker) }
                return model
            }, permissions: permissions)
        let signal = rig.signal
        model.onRequest = { signal.fire() }
        var next = 0
        rig.pool.makeTaskID = {
            next += 1
            return "c\(next)"
        }
        return DispatchRig(rig: rig, model: model)
    }

    static func freshSessions(_ root: URL? = nil) throws -> AgentSessions {
        try AgentSessions(root: root ?? TestTempRoot.url.appendingPathComponent("agent-dispatch-\(UUID().uuidString)"),
                          warnings: { _ in })
    }

    static func say(_ text: String) -> AssistantMessage { WorkerAgentPoolTests.say(text) }

    static func call(_ name: String, _ args: [String: String]) -> AssistantMessage { MainAgentNodeTests.call(name, args) }

    static func send(_ kind: String, _ instruction: String) -> AssistantMessage {
        call("dispatch_task", ["kind": kind, "instruction": instruction])
    }

    /// 主 Agent 派一件
    func dispatch(_ taskID: String, kind: String = "desktop") async {
        await rig.hub.receive(SourceEvent(id: "d-\(taskID)", type: "task.\(kind)", subject: taskID,
                                          body: .object(["instruction": .string("做 \(taskID)")])), from: "main")
    }

    func events(_ type: String) -> [SubscriberEvent] {
        ((try? rig.store.events(in: 0...Int.max).events) ?? []).filter { $0.type == type }
    }

    /// 主 Agent 会读的结果:没写收件人的
    func upstream(_ taskID: String) -> [SubscriberEvent] {
        (events("task.completed") + events("task.failed")).filter { event in
            event.subject == taskID && ResultAddress(event.body) == nil
        }
    }

    func column(_ taskID: String) -> TaskColumn? { rig.board.card(taskID: taskID)?.column }

    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await rig.until(condition, sourceLocation: sourceLocation)
    }

    func done(_ taskID: String) async throws {
        try await until { column(taskID)?.isFinished == true }
        await rig.pool.drainEmits()
    }
}

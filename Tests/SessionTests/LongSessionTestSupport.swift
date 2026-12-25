import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestTempRoot
import TestWaits
import Transcriber
@testable import Session

// 主 Agent 的长期会话、干活 Agent 的运行、读路径这些测试共用的替身与小工具(ADR-0033 之后:断言读会话日志里的事件)。
// 移植测试时把新写的共用替身放这里之前先想一下:好几个测试文件各自私有的替身不要往这里搬。

/// 按剧本回复(剧本用完重复最后一条),记下每次完整请求。
final class LedgerScriptedModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<AgentCore.AssistantMessage, Error>]
    private var seen: [ModelRequest] = []
    init(_ replies: [AgentCore.AssistantMessage]) { self.replies = replies.map { .success($0) } }
    init(results: [Result<AgentCore.AssistantMessage, Error>]) { self.replies = results }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let reply = lock.withLock {
            seen.append(request)
            return replies.count > 1 ? replies.removeFirst() : replies[0]
        }
        return AsyncThrowingStream {
            switch reply {
            case .success(let message): $0.yield(.done(message)); $0.finish()
            case .failure(let error): $0.finish(throwing: error)
            }
        }
    }

    var requests: [ModelRequest] { lock.withLock { seen } }
}

/// 立即成功的工具,带一个工具定义(请求配置里有工具清单)。
struct LedgerQuickTools: ToolExecuting {
    let output: String
    init(output: String = "做完了") { self.output = output }
    var specs: [ToolSpec] { [ToolSpec(name: "shell", description: "跑命令", parameters: [])] }
    func execute(_ call: ToolCall) async throws -> ToolResult { .success(output) }
}

struct LedgerQuietSensor: Sensing {
    func observe() async -> Observation { Observation(text: "屏幕") }
}

final class LedgerSilentPanel: StatusPresenting, @unchecked Sendable {
    var onGateDecision: (@MainActor (Bool) -> Void)?
    func show(_ phase: SessionPhase) {}
    func showHeard(_ text: String?) {}
}

struct LedgerSilentTranscriber: Transcribing {
    func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
    func endAndFinalize() async throws -> FinalTranscript { FinalTranscript(text: "", degraded: false) }
}

/// 落到临时目录的一套会话核心(测试用)。交回这套与它的根目录;根目录名带随机后缀,几个测试互不相干。
/// `textRedactor`:落盘抹密钥的抹除器(ADR-0033 第 12 节),不传原样
func tempSessions(_ name: String = "sessions", textRedactor: (@Sendable (String) -> String)? = nil) throws -> (sessions: AgentSessions, root: URL) {
    let root = TestTempRoot.url.appendingPathComponent("vela-\(name)-\(UUID().uuidString)")
    return (try AgentSessions(root: root, warnings: { _ in }, textRedactor: textRedactor), root)
}

/// 一场会话的 id:给定时刻加固定后缀(测试里可预知,按字典序就是时间序)
func sessionID(_ date: Date, suffix: String = "000001") -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return "\(formatter.string(from: date))-\(suffix)"
}

/// 往一套会话核心里建一场会话,id 与分类由测试定(要控制文件的新旧、排序时用);建好就落盘
func makeStoredSession(_ sessions: AgentSessions, id: String, kind: String, model: String? = nil,
                       taskRun: TaskRunHeader? = nil) async throws -> SessionLog {
    let session = try sessions.store.create(id, meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: kind, model: model, taskRun: taskRun)))
    try await sessions.store.flush(session)
    return session
}

/// 模拟进程退出:这场对话从登记处拿掉(写盘的句柄随之放开,另一个进程才接得回来),之后不再碰这个运行器。
/// 真正的崩溃留下的半截轮(没有 `turn/end`)这里模拟不出来,那一种由 `SessionCore` 的补收尾测试盖
@MainActor
func abandonProcess(_ runner: MainAgentRunner, sessions: AgentSessions) async {
    if let session = runner.session { await sessions.retire(session) }
}

/// 主 Agent 的长期会话(测试用):剧本模型、立即成功的工具、静默浮窗。
@MainActor
func makeMainRunner(_ model: any LanguageModel, sessions: AgentSessions = AgentSessions(), feed: ChatFeed = ChatFeed(),
                    tools: LedgerQuickTools = LedgerQuickTools(), compactor: any Compacting = NoCompaction(),
                    maxSteps: Int = 30) -> MainAgentRunner {
    MainAgentRunner(model: model, tools: tools, status: LedgerSilentPanel(), sessions: sessions, modelName: "glm", feed: feed,
                    compactor: compactor, maxSteps: maxSteps)
}

/// 一句用户的话(进收件口用):入账的写法就是 `text`
func userMessage(id: String, text: String) -> UserMessage {
    UserMessage(id: id, content: [.text(TextBlock(text: text))], source: .user)
}

extension MainAgentRunner {
    /// 打一句字并等这次运行收尾
    func run(typed text: String) async {
        receive(.person(id: "typed:\(text)", source: .text, transcript: text))
        // 带上限:模型被扣住时 settle 永远不返回,套件时限收不回来,测试进程会一直挂着
        _ = await TestWaits.boundedOnMain(within: .seconds(30)) { await self.settle() }
    }
}

extension SessionLog {
    /// 这场会话到目前为止的事件(按先后)
    var recordedEvents: [SessionEvent] { snapshotEvents() }

    /// 入账的用户的话与资料(原样追加的,按先后):标签加正文的写法
    var userTexts: [String] {
        snapshotEvents().compactMap { event in
            guard case .userMessage(let message) = event.data, event.surfaceOp == .append else { return nil }
            return SessionRequestAssembly.text(of: message.content)
        }
    }

    /// 回复的正文(非空的,按先后)
    var assistantTexts: [String] {
        snapshotEvents().compactMap { event in
            guard case .assistantMessage(let data) = event.data, event.surfaceOp == .append else { return nil }
            let text = SessionRequestAssembly.reply(from: data.message.content).text
            return text.isEmpty ? nil : text
        }
    }

    /// 模型调过的工具(按先后):调用 id 与工具名
    var toolCalls: [(id: String, name: String)] {
        snapshotEvents().flatMap { event -> [(id: String, name: String)] in
            guard case .assistantMessage(let data) = event.data, event.surfaceOp == .append else { return [] }
            return data.message.content.compactMap { block in
                guard case .toolCall(let call) = block else { return nil }
                return (call.id, call.name)
            }
        }
    }

    /// 某一种自有记录的载荷(`vela/*`),按先后
    func records(_ type: VelaRecordType) -> [JSONValue] {
        snapshotEvents().compactMap { event in
            guard case .plugin(let record) = event.data, record.type == type.rawValue else { return nil }
            return record.data
        }
    }

    /// 这场会话收件口的两格折到最后还剩什么
    var inboxQueues: InboxQueues {
        var state = InboxProjectionState()
        let projection = InboxProjection()
        for event in snapshotEvents() { state = (try? projection.apply(state, event: event)) ?? state }
        return projection.view(state)
    }
}

/// 等投影变更后排到主线程的那次刷新落地(消息列表跟投影走,收下到上屏之间隔一次主线程调度)。
/// 最多等一小会儿:等不到当场报红,而不是挂死
@MainActor
func feedSettled(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
    // 按墙钟等(最多两秒)。按让出次数数的话,整机满载时那点让出可能在主线程那一拍落地之前就用完,会偶发假红
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

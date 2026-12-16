import Foundation
import AgentCore
@testable import Session
import Transcriber
import StatusSurface

// 长期会话、账落盘相关测试共用的替身与小工具。

/// 测试里报一条 append 条目。
func appendedEvent(_ item: ConversationItem, seq: Int = 0) -> Appended {
    Appended(entry: LedgerEntry(seq: seq, kind: .item(item, .append)))
}

/// 按剧本回复(剧本用完重复最后一条),记下每次完整请求。
final class LedgerScriptedModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<AssistantMessage, Error>]
    private var seen: [ModelRequest] = []
    init(_ replies: [AssistantMessage]) { self.replies = replies.map { .success($0) } }
    init(results: [Result<AssistantMessage, Error>]) { self.replies = results }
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

func tempLedgerJournal(_ name: String = "ledger") -> SessionJournal {
    SessionJournal(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-\(name)-\(UUID().uuidString)"))
}

/// 写一场 Agent 记录:开场行(可接上一场)+ 若干行,交回会话 id。
func writeAgentSession(_ journal: SessionJournal, id: String, continues: String? = nil, _ entries: [JournalEntry]) async -> String {
    let tape = SessionTape(id: id, journal: journal, now: Date.init)
    await tape.record(.sessionStart(.init(kind: .agent)))
    if let continues { await tape.record(.continuation(.init(from: continues, ledgerItems: 0))) }
    for entry in entries { await tape.record(entry) }
    return id
}

/// 主 Agent 的长期会话(测试用):剧本模型、立即成功的工具、静默浮窗。
@MainActor
func makeMainRunner(_ model: any LanguageModel, journal: SessionJournal?, feed: ChatFeed = ChatFeed(),
                    tools: LedgerQuickTools = LedgerQuickTools(), compactor: any Compacting = NoCompaction(),
                    restoring: Task<RestoredLedger?, Never>? = nil) -> MainAgentRunner {
    MainAgentRunner(model: model, tools: tools, status: LedgerSilentPanel(), journal: journal, modelName: "glm", feed: feed,
                    compactor: compactor, restoring: restoring)
}

/// 打一句字的账上写法(id 按原话定,测试里可预知)
func typedEntry(_ text: String) -> ConversationItem {
    .user(EventInputLabel.render(source: .text, title: "typed:\(text)", body: "用户说:「\(text)」"))
}

extension MainAgentRunner {
    /// 打一句字并等这次运行收尾
    func run(typed text: String) async {
        receive(.person(id: "typed:\(text)", source: .text, transcript: text))
        await settle()
    }
}

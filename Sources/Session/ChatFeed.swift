import Combine
import Foundation
import AgentCore

/// 对话窗口的消息列表(ADR-0021):Agent 会话的完整视图,语音与文字发起的都在这里。
/// 纯数据,会话层产出、组装层渲染;`AgentFlow` 往里推事件,不认识界面。
/// 用 ObservableObject 而非 @Observable:AgentCore 的 `Observation` 类型会遮住同名系统模块。
@MainActor
public final class ChatFeed: ObservableObject {
    public enum Source: String, Sendable, Equatable {
        case voice, text
    }

    public enum ToolStatus: Sendable, Equatable {
        case running
        case ok(String)
        case failed(String)
    }

    public enum Kind: Sendable, Equatable {
        case user(String, Source)
        case assistant(String)
        case tool(callID: String, name: String, summary: String, status: ToolStatus)
        /// 提示行:新对话、已取消、出错、打断
        case notice(String)
    }

    public struct Message: Identifiable, Sendable, Equatable {
        public let id: Int
        public var kind: Kind
    }

    @Published public private(set) var messages: [Message] = []
    /// 有一轮正在进行(窗口显示进行中、发送即打断重开)
    @Published public private(set) var isRunning = false

    /// 正在流式写入的回复草稿(界面可先用轻量排版,完整回复到来再按 markdown 渲染)
    @Published public private(set) var draftID: Int?

    private var nextID = 0
    /// 本步流式回复草稿所在的位置(收到完整回复时替换)
    private var draftIndex: Int? {
        didSet { draftID = draftIndex.map { messages[$0].id } }
    }

    public init() {}

    // MARK: - 一轮

    public func startTurn(_ text: String, source: Source, newChain: Bool) {
        if newChain, !messages.isEmpty { add(.notice("新对话")) }
        add(.user(text, source))
        draftIndex = nil
        isRunning = true
    }

    /// 循环事件:思考开新草稿位、文字增量写草稿、日志追加落成消息。
    public func handle(_ event: LoopEvent) {
        switch event {
        case .thinking:
            draftIndex = nil
        case .textDelta(let delta):
            if let index = draftIndex, case .assistant(let text) = messages[index].kind {
                messages[index].kind = .assistant(text + delta)
            } else {
                add(.assistant(delta))
                draftIndex = messages.count - 1
            }
        case .appended(let item):
            append(item)
        case .executing, .toolFinished:
            break
        }
    }

    public func endTurn(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String?) {
        switch outcome {
        case .denied: add(.notice("已取消" + (reason.map { ":\($0)" } ?? "")))
        case .failed: add(.notice("出错" + (reason.map { ":\($0)" } ?? "")))
        case .interrupted: add(.notice("已打断"))
        case .rewritten: add(.notice("已改写选中文字"))
        case .done, .stepLimit, .empty: break
        }
        draftIndex = nil
        isRunning = false
    }

    /// 外部提示行(如文字消息没发出去)。
    public func addNotice(_ text: String) {
        add(.notice(text))
    }

    // MARK: - 回读

    /// 用会话日志填充(启动时回读上一条延续链)。
    public func seed(_ conversation: Conversation) {
        for item in conversation.items { append(item) }
        draftIndex = nil
    }

    // MARK: - 私有

    private func append(_ item: ConversationItem) {
        switch item {
        case .user(let text):
            if let said = Self.said(in: text) {
                add(.user(said, .voice))
            } else {
                add(.notice(text.trimmingCharacters(in: CharacterSet(charactersIn: "〔〕"))))
            }
        case .observation:
            break
        case .assistant(let message):
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = draftIndex {
                if text.isEmpty { remove(at: index) } else { messages[index].kind = .assistant(text) }
            } else if !text.isEmpty {
                add(.assistant(text))
            }
            draftIndex = nil
            for call in message.calls {
                add(.tool(callID: call.id, name: call.name, summary: call.argumentSummary, status: .running))
            }
        case .toolResult(let callID, _, let result):
            guard let index = messages.lastIndex(where: {
                if case .tool(let id, _, _, _) = $0.kind { return id == callID } else { return false }
            }), case .tool(let id, let name, let summary, _) = messages[index].kind else { return }
            messages[index].kind = .tool(callID: id, name: name, summary: summary,
                                         status: result.ok ? .ok(result.detail) : .failed(result.detail))
        }
    }

    /// 「用户说:「…」」消息里的原话(可多行;去掉其后的「用户指了」段落);不是这种格式返回 nil。
    static func said(in text: String) -> String? {
        let body = text.range(of: "\n用户指了").map { String(text[..<$0.lowerBound]) } ?? text
        let prefix = "用户说:「", suffix = "」"
        guard body.hasPrefix(prefix), body.hasSuffix(suffix), body.count >= prefix.count + suffix.count else { return nil }
        return String(body.dropFirst(prefix.count).dropLast(suffix.count))
    }

    private func add(_ kind: Kind) {
        messages.append(Message(id: nextID, kind: kind))
        nextID += 1
    }

    private func remove(at index: Int) {
        messages.remove(at: index)
        if let draft = draftIndex, draft > index { draftIndex = draft - 1 }
    }
}

import Foundation
import AgentCore

extension ChatFeed {
    /// 账上的原话 → 消息列表(纯值,不碰界面):回读(启动回填、切回旧对话)拼一个局部数组、最后一次赋值;
    /// 实时入账走同一套规则,只是作用在当前列表上、带着流式草稿的位置
    struct Projection {
        var messages: [Message] = []
        var nextID: Int
        /// 流式回复草稿所在的位置(回读为 nil):收到完整回复时就地替换
        var draft: Int?

        mutating func add(_ kind: Kind, mark: InputMark? = nil) {
            messages.append(Message(id: nextID, kind: kind, mark: mark))
            nextID += 1
        }

        mutating func apply(_ item: ConversationItem) {
            switch item {
            case .user(let text):
                if let said = ChatFeed.said(in: text) {
                    add(.user(said, .voice))
                } else if let label = EventInputLabel.parse(text) {
                    if label.source.isPerson {
                        add(.user(ChatFeed.said(in: label.body) ?? label.body, label.source))
                    } else {
                        add(.eventLabel(label.title, label.source))
                    }
                } else {
                    add(.notice(text.trimmingCharacters(in: CharacterSet(charactersIn: "〔〕"))))
                }
            case .observation:
                break
            case .assistant(let message):
                let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let index = draft {
                    if text.isEmpty { messages.remove(at: index) } else { messages[index].kind = .assistant(text) }
                } else if !text.isEmpty {
                    add(.assistant(text))
                }
                draft = nil
                for call in message.calls {
                    add(.tool(callID: call.id, name: call.name, summary: call.argumentSummary, status: .running))
                }
            case .toolResult(let callID, let name, let result):
                if name == TaskDispatchReceipt.toolName, placeTaskCard(callID: callID, result: result) { return }
                guard let index = toolRow(callID), case .tool(let id, let name, let summary, _) = messages[index].kind else { return }
                messages[index].kind = .tool(callID: id, name: name, summary: summary,
                                             status: result.ok ? .ok(result.detail) : .failed(result.detail))
            }
        }

        /// 派活的工具结果:把那一行工具调用换成任务卡(实时与回填都走这里)。认不出任务号就照常显示工具结果
        private mutating func placeTaskCard(callID: String, result: ToolResult) -> Bool {
            guard result.ok, let taskID = TaskDispatchReceipt.taskID(in: result.detail), let index = toolRow(callID) else { return false }
            messages[index].kind = .task(taskID: taskID)
            return true
        }

        private func toolRow(_ callID: String) -> Int? {
            messages.lastIndex { if case .tool(let id, _, _, _) = $0.kind { id == callID } else { false } }
        }
    }

    /// 每次压缩成功盖住的最后一条原话(append 起源)的账序号:切回旧对话回填时在它后面加分隔行
    static func compactionDividers(_ conversation: Conversation) -> Set<Int> {
        let appended = Set(conversation.entries.compactMap { entry -> Int? in
            if case .item(_, .append) = entry.kind { entry.seq } else { nil }
        })
        return Set(conversation.entries.compactMap { entry -> Int? in
            guard case .compactionSummary(let summary) = entry.kind else { return nil }
            return summary.covered.filter(appended.contains).max()
        })
    }
}

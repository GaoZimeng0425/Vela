import Foundation
import SessionCore

// 面上的系统提示词与某一时刻的 surface:拼历史请求与估算锚点用(ADR-0026 第 22 节)。

extension SessionRequestAssembly {
    /// 某一条事件之前那一刻面上开头那条 system 消息的正文(那次请求发出的系统提示词);那时还没有为 nil。
    public static func systemPrompt(before replySeq: SessionSeq, in session: SessionLog, events: [SessionEvent]? = nil) throws -> String? {
        let events = events ?? session.snapshotEvents()
        guard replySeq.value <= events.count else { return nil }
        let visible = try nodes(before: replySeq, in: session, events: events)
        guard let head = headNode(of: visible, { events[$0.value] }),
              case .systemMessage(let data) = events[head.value].data else { return nil }
        return text(of: data.message.content)
    }

    /// 某一条事件之前那一刻的 surface:从现在的面上把它之后的替换逐个倒回去,再截到它之前。
    static func nodes(before replySeq: SessionSeq, in session: SessionLog, events: [SessionEvent]) throws -> [SessionSeq] {
        var nodes = try session.surface().nodes
        for event in events[replySeq.value...].reversed() {
            guard case .replace = event.surfaceOp, let index = nodes.firstIndex(of: event.seq) else { continue }
            let shadowed = (event.sourceEventSeqs ?? []).filter { isSurfaceMessage(events[$0.value]) }
            nodes.replaceSubrange(index...index, with: shadowed)
        }
        return nodes.filter { $0 < replySeq }
    }

    /// 面上第一个 system 节点:开头那条系统提示词。
    static func headNode(of nodes: [SessionSeq], _ eventAt: (SessionSeq) -> SessionEvent?) -> SessionSeq? {
        nodes.first { if case .systemMessage? = eventAt($0)?.data { true } else { false } }
    }

    /// 这条事件是不是面上的一条消息(替换事件的 `sourceEventSeqs` 里混着压缩的开始与摘要,它们不在面上)。
    private static func isSurfaceMessage(_ event: SessionEvent) -> Bool {
        switch event.type {
        case "user/message", "assistant/message", "tool/result", "system/message", "developer/message": true
        default: false
        }
    }
}

import Foundation
@testable import TaskBoard

/// 一段事件的写法:按序号递增,收到时刻 = 1000 + 序号(看板不看时钟,时刻只从事件来)
struct EventScript {
    private(set) var events: [TaskBoardEvent] = []

    var nextSeq: Int { events.count + 1 }

    @discardableResult
    mutating func add(_ type: String, _ subject: String?, from source: String, body: String = "{}") -> TaskBoardEvent {
        let event = TaskBoardEvent(seq: nextSeq, type: type, subject: subject, source: source,
                                   recordedAt: 1000 + Double(nextSeq), body: Data(body.utf8))
        events.append(event)
        return event
    }

    mutating func dispatch(_ taskID: String, kind: String = "desktop", instruction: String = "打开备忘录", from source: String = "main") {
        add("task.\(kind)", taskID, from: source, body: #"{"instruction":"\#(instruction)"}"#)
    }

    mutating func progress(_ taskID: String, _ phase: String, tool: String? = nil, note: String? = nil, from source: String = "desktop") {
        var fields = [#""phase":"\#(phase)""#]
        if let tool { fields.append(#""tool":"\#(tool)""#) }
        if let note { fields.append(#""note":"\#(note)""#) }
        add("task.progress", taskID, from: source, body: "{\(fields.joined(separator: ","))}")
    }

    /// 带新字段的一步(说明、调用 id、成没成)
    mutating func step(_ taskID: String, _ phase: String, tool: String, callID: String, detail: String? = nil,
                       note: String? = nil, ok: Bool? = nil) {
        var fields = [#""phase":"\#(phase)""#, #""tool":"\#(tool)""#, #""callID":"\#(callID)""#]
        if let detail { fields.append(#""detail":"\#(detail)""#) }
        if let note { fields.append(#""note":"\#(note)""#) }
        if let ok { fields.append(#""ok":\#(ok)"#) }
        add("task.progress", taskID, from: "desktop", body: "{\(fields.joined(separator: ","))}")
    }

    mutating func completed(_ taskID: String, conclusion: String = "做完了", from source: String = "desktop") {
        add("task.completed", taskID, from: source,
            body: #"{"conclusion":"\#(conclusion)","journalID":"j-\#(taskID)","noticesRead":1,"noticesUnread":0}"#)
    }

    mutating func failed(_ taskID: String, reason: String, from source: String = "desktop") {
        add("task.failed", taskID, from: source, body: #"{"reason":"\#(reason)","journalID":"j-\#(taskID)"}"#)
    }
}

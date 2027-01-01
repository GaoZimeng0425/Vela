import AgentCore
import Foundation
import SessionCore

/// 一件任务的会话怎么开、怎么记:两种干活 Agent(Vela 自己的、外部的)共用
extension AgentSessions {
    /// 这一轮的会话:第一轮新建,接着做的打开原来那场(只认同一件任务的)
    func openTask(_ task: WorkerTask, profile: String, model: String?, frontApp: String? = nil) async throws -> SessionLog {
        guard let previous = task.resumes else {
            let header = TaskRunHeader(taskID: task.taskID, profile: profile, triggerSeq: task.triggerSeq, rootSeq: task.rootSeq)
            return try create(kind: Self.taskKind, model: model, frontApp: frontApp, taskRun: header)
        }
        // 先认会话头再打开:别的会话(主 Agent 开着的那场)碰都不碰
        guard await taskID(ofSession: previous) == task.taskID else {
            throw SessionError.invalidPayload("会话 \(previous) 不是任务 \(task.taskID) 的")
        }
        return try await open(previous)
    }

    /// 这场会话读得出来、是这件任务的
    func canReopen(_ sessionID: String, taskID: String) async -> Bool {
        guard await self.taskID(ofSession: sessionID) == taskID else { return false }
        return await segmentState(id: sessionID) == .readable
    }

    /// 追加一条 Vela 自有的记录(门控裁决、收尾);载荷的形状与转换器给旧数据写的一致
    static func note(_ type: VelaRecordType, _ value: some Encodable, in session: SessionLog) {
        do {
            let payload = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
            try session.append(.plugin(PluginRecord(type: type.rawValue, data: payload)))
        } catch {
            DebugLog.write("任务会话的 \(type.rawValue) 没写进:\(error)")
        }
    }
}

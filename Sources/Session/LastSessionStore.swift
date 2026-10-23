import Foundation
import AgentCore

/// 上次会话的落盘形态(ADR-0014):日志(观察已由编排层剥离图片)+ 结束时刻 + 放行记忆。
/// 重启后 30 分钟窗内仍可延续;为将来的历史回顾界面打地基。
public struct LastSessionRecord: Sendable, Equatable, Codable {
    public let conversation: Conversation
    /// 上次会话结束时刻(unix 秒;时间窗计时基准)
    public let endedAt: TimeInterval
    /// 已放行过的规则(延续链的放行记忆)
    public let grantedRuleIDs: Set<String>

    public init(conversation: Conversation, endedAt: TimeInterval, grantedRuleIDs: Set<String>) {
        self.conversation = conversation
        self.endedAt = endedAt
        self.grantedRuleIDs = grantedRuleIDs
    }
}

/// 单文件 JSON 存取:原子写;缺失/损坏静默返回 nil(全新开始,不崩)。
/// 写失败同样静默——落盘是尽力而为的便利,不该影响会话本身。
public struct LastSessionStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func write(_ record: LastSessionRecord) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: url, options: .atomic)
        } catch {
            AgentFlow.dbg("上次会话落盘失败: \(error.localizedDescription)")
        }
    }

    public func load() -> LastSessionRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(LastSessionRecord.self, from: data)
        } catch {
            AgentFlow.dbg("上次会话记录损坏,忽略: \(error.localizedDescription)")
            return nil
        }
    }
}

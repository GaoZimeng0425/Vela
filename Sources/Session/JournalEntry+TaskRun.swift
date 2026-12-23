import AgentCore
import Foundation

// 干活 Agent 一次运行的开场与收尾(ADR-0024 4.2 第 1、2 条;修订 ADR-0020 第 1 条):
// 一次运行一个会话记录文件(会话种类 task),开场行记下这件任务从哪来,收尾行记下它交付的结果。

extension JournalEntry {
    /// 开场行上的任务信息
    public struct TaskRunStart: Sendable, Equatable, Codable {
        /// 任务号(事件的 subject)
        public let taskID: String
        /// 用的哪份 profile(= 任务类型)
        public let profile: String
        /// 触发这次运行的事件序号(task.<kind> 那条)
        public let triggerSeq: Int
        /// 根事件序号(整条事件链的起点)
        public let rootSeq: Int

        public init(taskID: String, profile: String, triggerSeq: Int, rootSeq: Int) {
            self.taskID = taskID
            self.profile = profile
            self.triggerSeq = triggerSeq
            self.rootSeq = rootSeq
        }
    }

    /// 收尾行上的交付结果
    public struct TaskRunEnd: Sendable, Equatable, Codable {
        /// completed / failed(与结果事件的类型后缀一致)
        public let result: String
        /// 结论(完成时)
        public let conclusion: String?
        /// 失败原因(TaskFailureReason 的写法:stepsExhausted / stuck / approvalDenied / error / stopped / truncated)
        public let failureReason: String?
        /// 失败的补充说明
        public let detail: String?
        /// 捎话读到几条
        public let noticesRead: Int
        /// 没来得及读的捎话原文(运行结束时还在插队格里的)
        public let unreadNotices: [String]
        /// 这次运行的用量合计(ADR-0026 第 3 节);旧记录、没数据为 nil,落盘时不写
        public let usage: TokenUsage?

        public init(result: String, conclusion: String? = nil, failureReason: String? = nil, detail: String? = nil,
                    noticesRead: Int = 0, unreadNotices: [String] = [], usage: TokenUsage? = nil) {
            self.result = result
            self.conclusion = conclusion
            self.failureReason = failureReason
            self.detail = detail
            self.noticesRead = noticesRead
            self.unreadNotices = unreadNotices
            self.usage = usage
        }
    }
}

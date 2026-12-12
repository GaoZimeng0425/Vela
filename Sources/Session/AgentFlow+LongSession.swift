import Foundation
import AgentCore

// 长期会话的两个出口(ADR-0024 4.3 第 7 条、4.8 第 7 条):摘要连续失败时提示用户;手动「重新开始」另起一本账。

extension AgentFlow {
    /// 摘要连续失败几次提示用户一次(消息列表里一行系统提示;成功一次就重新数)。
    public static let summaryFailureNoticeThreshold = 3

    /// 账上从最近一次压缩成功(或开头)起,连着失败了几次。
    static func trailingSummaryFailures(_ ledger: Conversation) -> Int {
        var count = 0
        for entry in ledger.entries.reversed() {
            guard case .compactionEnd(let end) = entry.kind else { continue }
            if end.failure == nil { break }
            count += 1
        }
        return count
    }

    /// 压缩结束记录到了:失败就累计,达到阈值在消息列表里提示一次(调试日志另记原因);成功清零。
    /// 提示走消息列表而不是状态浮窗:浮窗正显示「思考中 / 执行中」,弹错会盖掉进行中的形态,且一闪就没。
    func noteCompactionEnd(_ end: CompactionEnd) {
        guard let failure = end.failure else {
            summaryFailures = 0
            return
        }
        summaryFailures += 1
        Self.dbg("摘要失败(连续第 \(summaryFailures) 次):\(failure)")
        if summaryFailures == Self.summaryFailureNoticeThreshold {
            feed?.addNotice("对话太长,已连续 \(summaryFailures) 次没能整理成检查点;上下文快满时请求可能失败。"
                            + "可以在菜单栏选「重新开始对话」另起一本(旧的归档,照常保留 30 天)")
        }
    }

    /// 「重新开始」的结果。
    public enum StartOverOutcome: Sendable, Equatable {
        /// 已归档旧账、另起一本
        case done
        /// 有运行在跑,没做(先停止再重新开始)
        case busy
        /// 新账的第一段没写进会话记录:什么都没清(否则重启又读回旧账,界面与账对不上)
        case notSaved
    }

    /// 重新开始(ADR-0024 4.3 第 7 条):把当前这本账归档、另起一本。旧记录照常保留到期(不再在主链上,按 30 天清),
    /// 记忆不动;放行记忆与状态块任务态一并清掉。会话记录里写一个新账的第一段(`ledger-restart`),重启拼账读到它为止。
    /// 与运行的串行由调用方保证:组装根经会话协调器把它排成一场会话(`SessionCoordinator.runWhenIdle`),
    /// 做的过程中来的话排在它之后;这里的 `isRunning` 只是兜底。
    /// Esc / 点按热键不取消进行中的重新开始:这里不看取消,一旦开始就做完(只写一行、很快),之后才轮到别的会话。
    public func startOver() async -> StartOverOutcome {
        await awaitRestore()
        guard !isRunning else { return .busy }
        let archived = lastSessionID
        var newHead: String?
        if let journal {
            let tape = await journal.open(.init(kind: .agent, model: modelName))
            await tape.record(.ledgerRestart(.init(archived: archived)))
            guard await tape.failedWrites == 0 else {
                try? FileManager.default.removeItem(at: journal.fileURL(for: tape.id))  // 写了一半的不留,免得被当成新账
                feed?.addNotice("没能写入会话记录,没有重新开始:对话照旧接着")
                Self.dbg("重新开始失败:新账第一段写盘失败,旧账(最新一段 \(archived ?? "无"))照旧")
                return .notSaved
            }
            newHead = tape.id
        }
        lastSessionID = newHead
        lastLog = nil
        unjournaledEntries = []
        summaryFailures = 0
        approvalMemory.reset()
        await context.beginNewConversation()
        feed?.startOver()
        Self.dbg("重新开始:旧账(最新一段 \(archived ?? "无"))归档,另起一本")
        return .done
    }
}

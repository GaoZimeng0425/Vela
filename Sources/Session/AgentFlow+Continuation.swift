import Foundation
import AgentCore

// MARK: - 长期会话(ADR-0024 4.3):账一直接着;放行记忆与状态块任务态仍按时间清

extension AgentFlow {
    /// 距上次运行结束超过 `window`(或还没有运行过):放行记忆与状态块任务态该清了。不管账。
    static func isStale(lastEndedAt: TimeInterval?, now: TimeInterval, window: TimeInterval) -> Bool {
        guard let lastEndedAt else { return true }
        return now - lastEndedAt > window
    }

    /// 内存里的账只留模型视图要用的那段(ADR-0024 4.8;评审:长账的内存与回填随保留期增长):丢掉视图下界之前的前缀
    /// (`Conversation.viewFloorSeq`,丢掉后折叠出的视图逐条相同),并剥离截图字节(会话记录里截图另存成文件,
    /// 运行期与重启读回的一致)。更早的条目仍在会话记录里,按需读。重启拼账与每轮收尾都过这一道。
    nonisolated static func memoryLedger(_ ledger: Conversation) -> Conversation {
        guard let floor = ledger.viewFloorSeq else { return ledger.strippingImages() }
        return ledger.droppingEntries(before: floor).strippingImages()
    }

    /// 拼回的账装进来(启动时;后台拼账时由第一次运行开头等它)。
    func apply(_ seed: RestoredLedger) {
        lastLog = seed.conversation
        unjournaledEntries = seed.unjournaledEntries
        lastEndedAt = seed.endedAt
        lastSessionID = seed.sessionId
        approvalMemory.replaceAll(seed.grantedRuleIDs)
        summaryFailures = Self.trailingSummaryFailures(seed.conversation)
        feed?.seed(seed.conversation, unread: seed.unreadInputs)  // 对话窗口回填最近的原样投影(ADR-0021);没读到的标「未处理」
        if case let issues = seed.conversation.foldIssues, !issues.isEmpty {
            Self.dbg("账面警告(重启重建):" + issues.map(\.description).joined(separator: ";"))
        }
    }

    /// 后台拼账还没装进来就等它装好。几处同时等(启动回填、第一次运行、重新开始)都等同一个任务;
    /// 先醒的那个装账并清掉任务,其余醒来时账已装好、直接返回——不能有人先清任务、别人以为装好了就往下走。
    public func awaitRestore() async {
        guard let pending = pendingRestore else { return }
        let seed = await pending.value
        guard pendingRestore == pending else { return }  // 别的等待者已经装好
        pendingRestore = nil
        if let seed { apply(seed) }
    }

    /// 开场那一轮的账:接着这本长期会话往下记(ADR-0024 4.3 第 1 条:没有时间窗、没有条数截断)。
    /// 距上次运行结束超过 `approvalAndTaskStateResetWindow` 只清放行记忆与状态块任务态,账照旧接着;
    /// 清理先于执行器:不能误清本场(Edit 快路径)的放行。
    func openingConversation(_ opening: OpeningInput, recorder: AgentRecorder) async -> Conversation {
        var conversation = lastLog ?? Conversation()
        if let from = lastSessionID {
            await recorder.record(.continuation(.init(from: from, ledgerItems: conversation.items.count)))
        }
        // 重启时补的「已取消」结果(或作废调用的替换)已在账上,随这次运行补记进会话记录
        for entry in unjournaledEntries { await recorder.record(ledger: entry) }
        unjournaledEntries = []
        // 这个文件已经接上了链(写了 continuation 或账条目):下一次运行就接在它之后,不管这一轮怎么收尾——
        // 改写快路径成功时不走循环收尾,若仍接在旧文件之后,链会在这里分叉,重启读到的账与运行期对不上
        if let sessionID = recorder.sessionID, recorder.hasWritten {
            lastSessionID = sessionID
        }
        if Self.isStale(lastEndedAt: lastEndedAt, now: now(), window: approvalAndTaskStateResetWindow) {
            approvalMemory.reset()
            await context.beginNewConversation()  // 状态块:任务态(轨迹/已发现元素/前台)丢弃,已知应用保留(机器事实)
            Self.dbg("距上次运行超过 \(Int(approvalAndTaskStateResetWindow / 60)) 分钟:清放行记忆与状态块任务态,账照旧接着")
        }
        conversation.append(.user(opening.said))
        feed?.startTurn(opening.text, source: opening.source)
        return conversation
    }

    // MARK: - 一场的结局

    /// 一场里几轮结局的轻重(session-end 记最重的那一轮;同样重取后来的)。
    static func severity(_ outcome: JournalEntry.SessionEnd.Outcome) -> Int {
        switch outcome {
        case .empty: 0
        case .rewritten: 1
        case .done: 2
        case .stepLimit: 3
        case .denied: 4
        case .failed: 5
        case .interrupted: 6
        }
    }
}

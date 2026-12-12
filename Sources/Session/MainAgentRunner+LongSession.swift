import Foundation
import AgentCore

// 长期会话(ADR-0024 4.3):账一直接着;重启拼回;摘要连续失败提示;手动「重新开始」另起一本。
// 主 Agent 没有执行类工具,不再有放行记忆与状态块任务态,也就没有「隔 30 分钟清」的过渡(第 7 节)。

extension MainAgentRunner {
    /// 拼回的账装进来。最近一次运行里没读到的输入:人说的标「未处理」、不自动跑;
    /// 任务结果、Webhook、定时是既成的事实,照常开一轮转述(4.4 第 9 条)。
    func apply(_ seed: RestoredLedger) {
        lastLog = seed.conversation
        unjournaledEntries = seed.unjournaledEntries
        lastSessionID = seed.sessionId
        summaryFailures = AgentFlow.trailingSummaryFailures(seed.conversation)
        let unread = seed.unreadInputs
        feed?.seed(seed.conversation, unread: unread.filter { $0.source.isPerson })
        for note in unread where !note.source.isPerson {
            let label = EventInputLabel.parse(note.text)
            receive(MainAgentInput(id: note.id, text: note.text, display: label?.title ?? note.text,
                                   source: note.source, speaks: false))
        }
    }

    /// 后台拼账还没装进来就等它装好(几处同时等都等同一个任务,先醒的装账)。
    public func awaitRestore() async {
        guard let pending = pendingRestore else { return }
        let seed = await pending.value
        guard pendingRestore == pending else { return }
        pendingRestore = nil
        if let seed { apply(seed) }
    }

    /// 这次运行接着的账:接上记录文件链,补记重启时补的条目。
    func openingLedger(recorder: AgentRecorder) async -> Conversation {
        let conversation = lastLog ?? Conversation()
        if let from = lastSessionID {
            await recorder.record(.continuation(.init(from: from, ledgerItems: conversation.items.count)))
        }
        for entry in unjournaledEntries { await recorder.record(ledger: entry) }
        unjournaledEntries = []
        if let sessionID = recorder.sessionID, recorder.hasWritten { lastSessionID = sessionID }
        return conversation
    }

    /// 压缩结束:失败累计,达到阈值在消息列表里提示一次;成功清零。
    func noteCompactionEnd(_ end: CompactionEnd) {
        guard end.failure != nil else {
            summaryFailures = 0
            return
        }
        summaryFailures += 1
        if summaryFailures == AgentFlow.summaryFailureNoticeThreshold {
            feed?.addNotice("对话太长,已连续 \(summaryFailures) 次没能整理成检查点;上下文快满时请求可能失败。"
                            + "可以在菜单栏选「重新开始对话」另起一本(旧的归档,照常保留 30 天)")
        }
    }

    /// 重新开始(4.3 第 7 条):把当前这本账归档、另起一本;有运行在跑不做。
    public func startOver() async -> AgentFlow.StartOverOutcome {
        await awaitRestore()
        guard !isRunning else { return .busy }
        let archived = lastSessionID
        var newHead: String?
        if let journal {
            let tape = await journal.open(.init(kind: .agent, model: modelName))
            await tape.record(.ledgerRestart(.init(archived: archived)))
            guard await tape.failedWrites == 0 else {
                try? FileManager.default.removeItem(at: journal.fileURL(for: tape.id))
                feed?.addNotice("没能写入会话记录,没有重新开始:对话照旧接着")
                return .notSaved
            }
            newHead = tape.id
        }
        lastSessionID = newHead
        lastLog = nil
        unjournaledEntries = []
        summaryFailures = 0
        feed?.startOver()
        return .done
    }
}

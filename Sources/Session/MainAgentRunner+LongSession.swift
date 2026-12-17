import Foundation
import AgentCore

// 长期会话(ADR-0024 4.3):账一直接着;重启拼回;摘要连续失败提示;手动「重新开始」另起一本。
// 主 Agent 没有执行类工具,不再有放行记忆与状态块任务态,也就没有「隔 30 分钟清」的过渡(第 7 节)。

extension MainAgentRunner {
    /// 摘要连续失败几次提示用户一次(消息列表里一行系统提示;成功一次就重新数)。
    public static let summaryFailureNoticeThreshold = 3

    /// 「重新开始」的结果。
    public enum StartOverOutcome: Sendable, Equatable {
        /// 已归档旧账、另起一本
        case done
        /// 有运行在跑,没做(先停止再重新开始)
        case busy
        /// 新账的第一段没写进会话记录:什么都没清(否则重启又读回旧账,界面与账对不上)
        case notSaved
    }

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

    /// 内存里的账只留模型视图要用的那段(ADR-0024 4.8):丢掉视图下界之前的前缀(丢掉后折叠出的视图逐条相同),
    /// 并剥离截图字节。更早的条目仍在会话记录里,按需读。重启拼账与每轮收尾都过这一道。
    nonisolated static func memoryLedger(_ ledger: Conversation) -> Conversation {
        guard let floor = ledger.viewFloorSeq else { return ledger.strippingImages() }
        return ledger.droppingEntries(before: floor).strippingImages()
    }

    /// 一场里几轮结局的轻重(session-end 记最重的那一轮;同样重取后来的)。
    static func severity(_ outcome: JournalEntry.SessionEnd.Outcome) -> Int {
        switch outcome {
        case .empty: 0
        case .rewritten: 1
        case .done: 2
        // 输出被截断:内容照常留着,但这一轮没做完——比做完重,比到墙轻
        case .truncated: 3
        case .stepLimit: 4
        case .stuck: 5
        case .denied: 6
        case .failed: 7
        case .interrupted: 8
        }
    }

    /// 拼回的账装进来。最近一次运行里没读到的输入(ADR-0024 4.4 第 9 条):人说的、Webhook、定时标「未处理」、不自动跑;
    /// 只有任务结果三类是既成的事实,照常开一轮转述——但不从记录里读回来跑:由 hub 把它们重投一遍
    /// (组装根按 `unreadEventIDs` 认),这样有产出句柄、按根事件定播报,与运行期一样。
    func apply(_ seed: RestoredLedger) {
        lastLog = seed.conversation
        unjournaledEntries = seed.unjournaledEntries
        lastSessionID = seed.sessionId
        summaryFailures = Self.trailingSummaryFailures(seed.conversation)
        let unread = seed.unreadInputs
        feed?.seed(seed.conversation, unread: unread.filter { $0.source != .task })
        unreadEventIDs = Set(unread.filter { $0.source == .task }.map(\.id))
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
        DebugLog.write("摘要失败(连续第 \(summaryFailures) 次):\(end.failure ?? "")")
        if summaryFailures == Self.summaryFailureNoticeThreshold {
            feed?.addNotice("对话太长,已连续 \(summaryFailures) 次没能整理成检查点;上下文快满时请求可能失败。"
                            + "可以在菜单栏选「重新开始对话」另起一本(旧的归档,照常保留 30 天)")
        }
    }

    /// 重新开始(4.3 第 7 条):把当前这本账归档、另起一本;有运行在跑不做。
    /// 判断之后当场占位:新账第一段当场发号(文件序在之后来的输入之前),整件事排进运行链——
    /// 之后来的输入照常开运行,但排在它后面、接着新账做,重新开始不会被悄悄撤销。
    public func startOver() async -> StartOverOutcome {
        await awaitRestore()
        guard !isRunning, !startOverPending else { return .busy }
        startOverPending = true
        let tape = journal?.makeTape()
        let work = enqueue { [weak self] () -> StartOverOutcome in
            guard let self else { return .done }
            defer { self.startOverPending = false }
            return await self.restartLedger(tape)
        }
        onStartOverClaimed?()
        return await work.value
    }

    private func restartLedger(_ tape: SessionTape?) async -> StartOverOutcome {
        let archived = lastSessionID
        var newHead: String?
        if let journal, let tape {
            await tape.record(.sessionStart(.init(kind: .agent, model: modelName)))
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

import Foundation
import AgentCore

// 切回旧对话(/resume,ADR-0032):把「重新开始」「切回」归档的一本旧账接回来,主 Agent 接着它记,当前这本照常归档。
// 切回时新写一段(`ledger-resume`):文件名最新,重启从它沿接续行读到旧账——不改旧文件的名字。
// 与「重新开始」、手动压缩排在同一条运行链上,占位同它们。

extension MainAgentRunner {
    /// 切回的结果。
    public enum ResumeOutcome: Sendable, Equatable {
        /// 已切回:内存账换成旧的那本,对话列表显示它的完整历史
        case done
        /// 有运行在跑,或重新开始 / 手动压缩 / 上一次切回还没做完:没切
        case busy
        /// 没有这本可切回的旧账(id 不对、已清、或就是当前这本)
        case notFound
        /// 切回的那一段没写进会话记录:什么都没换(否则重启读到的与内存里的对不上)
        case notSaved
    }

    /// 有运行在跑,或重新开始、手动压缩、切回旧对话已占位还没做完:这期间这几件都答「正在进行」
    var ledgerBusy: Bool { isRunning || startOverPending || compactPending || resumePending }

    /// 能切回的旧对话(当前这本除外),最近用过的在前。放后台读盘;每本按头一段记下,只读新出现或变了的本。
    /// 调用方被取消时读盘在下一本之前停下,交回空表
    public func resumableConversations() async -> [ResumableConversation] {
        guard let journal else { return [] }
        let cache = resumableCache
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                journal.resumableConversations(cache: cache, isCancelled: { flag.isCancelled }) ?? []
            }.value
        } onCancel: {
            flag.cancel()
        }
    }

    /// 切回旧对话:有运行在跑不做;判断之后当场占位、当场发号(切回那一段的文件序在之后来的输入之前),排进运行链——
    /// 之后来的输入排在它后面、接着切回的那本做
    public func resume(_ id: String) async -> ResumeOutcome {
        await awaitRestore()
        guard !ledgerBusy else { return .busy }
        resumePending = true
        let tape = journal?.makeTape()
        let work = enqueue { [weak self] () -> ResumeOutcome in
            guard let self else { return .notFound }
            defer { self.resumePending = false }
            return await self.switchLedger(to: id, tape: tape)
        }
        onResumeClaimed?()
        return await work.value
    }

    /// 旧账整本只读一遍:校验(是归档的一本、账上有话)、拼账与对话列表的完整历史都用这一次读到的
    private func switchLedger(to id: String, tape: SessionTape?) async -> ResumeOutcome {
        guard let journal, let tape else { return .notFound }
        let book = await Task.detached(priority: .userInitiated) { () -> ResumableBook? in
            guard journal.ledgerBooks().dropFirst().contains(where: { $0.head == id }) else { return nil }
            return journal.resumableBook(id)
        }.value
        guard let book else { return .notFound }
        await tape.record(.sessionStart(.init(kind: .agent, model: modelName)))
        await tape.record(.ledgerResume(.init(resumed: id, archived: lastSessionID)))
        guard await tape.failedWrites == 0 else {
            try? FileManager.default.removeItem(at: journal.fileURL(for: tape.id))
            feed?.addNotice("没能写入会话记录,没有切回:对话照旧接着")
            return .notSaved
        }
        // 按重启的读法拼账(模型视图照旧按视图下界);对话列表用整本,压缩前的原话也回填
        guard let restored = await Task.detached(priority: .userInitiated, operation: {
            journal.restoreResumed(book, resumeSegment: tape.id)
        }).value else {
            try? FileManager.default.removeItem(at: journal.fileURL(for: tape.id))
            return .notFound
        }
        lastLog = restored.conversation
        lastSessionID = restored.sessionId
        unjournaledEntries = restored.unjournaledEntries
        summaryFailures = Self.trailingSummaryFailures(restored.conversation)
        feed?.showHistory(book.whole, notice: "已切回 \(Self.resumeTime(book.summary.lastAt)) 的对话")
        return .done
    }

    /// 「已切回 12月15日 14:30 的对话」里的时刻(本地时区)
    public nonisolated static func resumeTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}

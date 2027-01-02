import AgentCore
import Foundation
import SessionCore

// 手动压缩(对话窗口 /compact):空闲时把当前这场对话压一次。与「重新开始」一样排进运行链,
// 日志不会被运行与压缩同时接着记;压缩走与自动压缩同一条路(压缩器往会话日志追加)。
// 检查点在压缩收尾时当场报给组装根(`settleCompactionEvents`),消息列表变了也照旧处理一次。
// 事件在内存里追加必然成功,不再有「没存下」这一分支:写盘失败由排空时响亮拒绝(ADR-0033 第 11.9 节)。

extension MainAgentRunner {
    /// 手动压缩的结果。
    public enum CompactOutcome: Sendable, Equatable {
        /// 压完了(摘要成检查点,或至少瘦了工具结果)
        case done
        /// 有运行在跑,或上一次手动压缩 / 重新开始还没做完:没压
        case busy
        /// 对话太短:保留尾部之前没有可压的条目,日志不动
        case nothingToCompact
        /// 摘要失败(原因同自动压缩);日志上照常记了开始与带原因的结束
        case failed(String)
        /// 压缩中被停止(Esc):摘要请求随之取消
        case cancelled
    }

    /// 手动压缩已占位、还没做完(组装根据此在这期间占用 Esc 当停止键)
    public var isCompacting: Bool { compactPending }

    /// 手动压缩:有运行在跑不做;判断之后当场占位、排进运行链(之后来的输入排在它后面,接着压过的对话做)。
    /// 停止(`stop()`)取消它。不问「压缩之前」挂钩,理由见 `CompactionReason.manual`
    public func compact() async -> CompactOutcome {
        guard !ledgerBusy else { return .busy }
        compactPending = true
        let work = enqueue { [weak self] () -> CompactOutcome in
            guard let self else { return .nothingToCompact }
            defer {
                self.compactWork = nil
                self.compactPending = false
            }
            return await self.compactDialogue()
        }
        compactWork = work
        return await work.value
    }

    private func compactDialogue() async -> CompactOutcome {
        guard !Task.isCancelled else { return .cancelled } // 排在运行链上还没轮到就被停了
        guard let session, session.seq.value > 0 else { return .nothingToCompact }
        let before = session.seq.value
        _ = await compactor.compact(session, turn: nil, envelope: await manualEnvelope(session), reason: .manual)
        // 这次压缩追加的事件:没开过压缩(太短)不算;开了看它怎么结束的
        var started = false
        var failure: String?
        for event in session.snapshotEvents()[before...] {
            switch event.data {
            case .compactionStart: started = true
            case .compactionEnd(let end): failure = end.error
            default: break
            }
        }
        // 检查点这时已经在日志里:当场报给组装根,不等消息列表变(空闲时手动压缩之后列表不会再变)。
        // 压缩中被停止也照报:落在日志里的就算数,返回的结局另算
        settleCompactionEvents()
        guard !Task.isCancelled else { return .cancelled }
        guard started else { return .nothingToCompact }
        if let failure { return .failed(failure) }
        do {
            try await sessions.store.flush(session)
        } catch {
            return .failed("会话记录没写进:\(error.localizedDescription)")
        }
        return .done
    }

    /// 摘要请求对话以外的部分:系统提示词取这场对话日志里生效的那条(与上一次请求同一份前缀,命中缓存),
    /// 日志里没有就照运行时的拼法现拼(配置里的系统提示词 + skill 正文 + skill 目录;不为它拉起 server)。
    /// 不带状态块——只影响记账,手动压缩不看触发线
    private func manualEnvelope(_ session: SessionLog) async -> RequestEnvelope {
        let history = try? SessionRequestAssembly.history(of: session, images: NoSessionImages())
        var system = history?.system
        if system?.isEmpty != false { system = await systemPrompt(for: profile, tools: tools).map(\.text).joined() }
        return RequestEnvelope(system: system ?? profile.systemPrompt, tools: ToolLoading.sent(tools.specs, in: history?.items ?? []),
                               runtimeContext: nil, runFirstSeq: nil, observes: false)
    }
}

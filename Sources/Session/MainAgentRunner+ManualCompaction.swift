import Foundation
import AgentCore

// 手动压缩(对话窗口 /compact):空闲时把主 Agent 的账压一次。与「重新开始」一样排进运行链,
// 账不会被运行与压缩同时接着记;压缩记录走与自动压缩同一条路(事件实例上的「压缩入账」),
// 会话记录照常换段落盘、检查点照常报给记忆,重启照常拼回。

extension MainAgentRunner {
    /// 手动压缩的结果。
    public enum CompactOutcome: Sendable, Equatable {
        /// 压完了(摘要成检查点,或至少瘦了工具结果),已落盘
        case done
        /// 有运行在跑,或上一次手动压缩 / 重新开始还没做完:没压
        case busy
        /// 账太短:保留尾部之前没有可压的条目,账不动、不写记录
        case nothingToCompact
        /// 摘要失败(原因同自动压缩);账上照常记了开始与带原因的结束
        case failed(String)
        /// 压缩记录没写进会话记录:内存里的账不动(否则重启拼回的与内存里的对不上)
        case notSaved
        /// 压缩中被停止(Esc):摘要请求随之取消,账、记录、检查点都不动
        case cancelled
    }

    /// 手动压缩已占位、还没做完(组装根据此在这期间占用 Esc 当停止键)
    public var isCompacting: Bool { compactPending }
    /// 手动压缩:有运行在跑不做;判断之后当场占位、排进运行链(之后来的输入排在它后面,接着压过的账做)。
    /// 停止(`stop()`)取消它。不问「压缩之前」挂钩,理由见 `CompactionReason.manual`
    public func compact() async -> CompactOutcome {
        await awaitRestore()
        guard !isRunning, !startOverPending, !compactPending else { return .busy }
        compactPending = true
        // 占位这一刻就发号(当前段与换段用的下一段):压缩期间来的输入开的运行发号在后,文件序与先后一致,
        // 重启沿最新一段拼账不会把那次运行丢掉(同「重新开始」)。账太短没用上就不写,不产生文件
        let tapes = ReservedTapes(journal)
        let work = enqueue { [weak self] () -> CompactOutcome in
            guard let self else { return .nothingToCompact }
            defer {
                self.compactWork = nil
                self.compactPending = false
            }
            return await self.compactLedger(tapes)
        }
        compactWork = work
        return await work.value
    }

    private func compactLedger(_ tapes: ReservedTapes?) async -> CompactOutcome {
        guard !Task.isCancelled else { return .cancelled }  // 排在运行链上还没轮到就被停了
        guard let ledger = lastLog, !ledger.entries.isEmpty else { return .nothingToCompact }
        let compacted = await compactor.compact(ledger, envelope: await manualEnvelope(ledger), reason: .manual)
        // 被停:压出来的(多半是原样交回)不要。此时什么都还没写、没播报,内存账与各计数都没动,不用还原
        guard !Task.isCancelled else { return .cancelled }
        let added = compacted.entries.filter { $0.seq >= ledger.nextSeq }
        guard !added.isEmpty else { return .nothingToCompact }
        // 写盘这段不再响应取消(写到一半停下会留半截记录):另起任务,不继承取消
        return await Task { @MainActor in await self.commit(ledger, compacted: compacted, added: added, tapes: tapes) }.value
    }

    /// 压缩追加的条目落盘、播报;写进去了才换内存账、报检查点,没写进去就还原
    private func commit(_ ledger: Conversation, compacted: Conversation, added: [LedgerEntry],
                        tapes: ReservedTapes?) async -> CompactOutcome {
        let failure = added.lazy.compactMap { entry -> String? in
            if case .compactionEnd(let end) = entry.kind { end.failure } else { nil }
        }.first
        let saved = (sessionID: lastSessionID, unjournaled: unjournaledEntries)
        let recorder = AgentRecorder.opening(.init(kind: .agent, model: modelName), journal: journal, model: modelName,
                                             reserved: tapes)
        recorderRelay.begin(recorder)  // 会话记录最先收到,压缩成功时由它换新段
        _ = await openingLedger(recorder: recorder)
        heldCheckpoints = []
        for entry in added { await announce(entry) }
        let checkpoints = heldCheckpoints ?? []
        heldCheckpoints = nil
        await recorder.end(failure == nil ? .done : .failed, reason: failure.map { "手动压缩失败:\($0)" })
        recorderRelay.end()

        guard await recorder.failedWrites() == 0 else {
            // 同「重新开始」写不进时:这次开出的各段删掉,记录链接回原处(否则重启可能从半截的新段拼账)
            if let journal {
                for id in recorder.segmentIDs { try? FileManager.default.removeItem(at: journal.fileURL(for: id)) }
            }
            lastSessionID = saved.sessionID
            unjournaledEntries = saved.unjournaled
            summaryFailures = Self.trailingSummaryFailures(ledger)
            DebugLog.write("手动压缩的记录没写进会话记录,账不动")
            return .notSaved
        }
        lastLog = Self.memoryLedger(compacted)
        lastSessionID = recorder.sessionID ?? lastSessionID
        for checkpoint in checkpoints { onCheckpointRecorded?(checkpoint) }
        return failure.map(CompactOutcome.failed) ?? .done
    }

    /// 按循环的分法报压缩追加的条目(`AgentLoop` 的压缩检查口同款):append 报 Appended,请求配置报 RequestAppended,
    /// 其余(替换条目、压缩记录)报 CompactionAppended。挂钩出错不挡压缩——账已经压好了
    private func announce(_ entry: LedgerEntry) async {
        do {
            switch entry.kind {
            case .item(_, .append): try await events.emit(Appended(entry: entry))
            case .request: try await events.emit(RequestAppended(entry: entry))
            default: try await events.emit(CompactionAppended(entry: entry))
            }
        } catch {
            DebugLog.write("手动压缩播报 #\(entry.seq) 出错:\(error)")
        }
    }

    /// 摘要请求账以外的部分:取账上最近一次请求配置的系统提示词与工具定义(与上一次请求同一份前缀,命中缓存);
    /// 账上没有(压缩后旧段丢掉了)就照运行时的拼法现拼(系统提示词 + skill 目录)。不带状态块——只影响记账,手动压缩不看触发线
    private func manualEnvelope(_ ledger: Conversation) async -> RequestEnvelope {
        let last = ledger.latestRequest?.config
        var system = last?.system
        if system == nil { system = MainAgentPrompt.text + (await skillCatalog?.render() ?? "") }
        return RequestEnvelope(system: system ?? MainAgentPrompt.text, tools: last?.tools ?? tools.specs,
                               runtimeContext: nil, runFirstSeq: nil, observes: false)
    }
}

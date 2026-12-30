import AgentCore
import Foundation
import SessionCore

// 切回旧对话(/resume,ADR-0032):把「重新开始」「切回」搁下的一场旧对话接回来,主 Agent 接着它记,当前这场照常搁下。
// 切回时往接回来的那场里追加一条谱系记录(`vela/ledger-resume`):这场从此又是最新改动过的一场,重启接回的就是它。
// 与「重新开始」、手动压缩排在同一条运行链上,占位同它们。「从这里另开一条对话」(ADR-0059 第四批)也在这一节:分叉出一场再切过去。

extension MainAgentRunner {
    /// 切回的结果。
    public enum ResumeOutcome: Sendable, Equatable {
        /// 已切回:接着旧的那场记,对话列表显示它的完整历史
        case done
        /// 有运行在跑,或重新开始 / 手动压缩 / 上一次切回还没做完:没切
        case busy
        /// 没有这场可切回的旧对话(id 不对、已清、或就是当前这场)
        case notFound
        /// 当前这场对话没写完盘:什么都没换(否则重启接回的与刚才聊的对不上)
        case notSaved
    }

    /// 有运行在跑,或重新开始、手动压缩、切回旧对话已占位还没做完:这期间这几件都答「正在进行」
    var ledgerBusy: Bool { isRunning || startOverPending || compactPending || resumePending }

    /// 能切回的旧对话(当前这场除外),最近改动过的在前。放后台读:摘要取投影缓存里的消息列表(零盘读),
    /// 缓存里没有的那场把事件读回来现折
    public func resumableConversations() async -> [ResumableConversation] {
        let sessions = sessions
        let current = session?.id
        return await Task.detached(priority: .userInitiated) { () -> [ResumableConversation] in
            let stored = await sessions.stored(kind: AgentSessions.dialogueKind)
            var list: [ResumableConversation] = []
            for snapshot in stored where snapshot.header.id != current {
                // 账上没有话的不列(只记了一句话的录音、开了一场还没说上就退出的)
                if let summary = await sessions.dialogueSummary(snapshot), summary.messageCount > 0 { list.append(summary) }
            }
            return list
        }.value
    }

    /// 切回旧对话:有运行在跑不做;判断之后当场占位,排进运行链——之后来的输入进收件口、开运行,排在它后面、
    /// 接着切回的那场做;那场收件口里遗留的没读输入接着处理(ADR-0033 第 1 节第 11 条)
    public func resume(_ id: String) async -> ResumeOutcome {
        guard !ledgerBusy else { return .busy }
        resumePending = true
        let work = enqueue { [weak self] () -> ResumeOutcome in
            guard let self else { return .notFound }
            defer { self.resumePending = false }
            return await self.switchDialogue(to: id)
        }
        onResumeClaimed?()
        return await work.value
    }

    private func switchDialogue(to id: String) async -> ResumeOutcome {
        guard let stored = await sessions.stored(kind: AgentSessions.dialogueKind).first(where: { $0.header.id == id }),
              id != session?.id else { return .notFound }
        // 提示里说的是它上次聊到什么时候:接回来就会动到文件,修改时间要先记下
        let lastAt = AgentSessions.lastActivity(stored)
        // 先把要切回的那场接回来:接不回来时当前这场原样不动(从登记处拿掉之后它再记的东西就落不了盘了)
        guard let target = try? await sessions.open(id) else {
            DebugLog.write("切回的对话 \(id) 接不回来")
            feed?.addNotice("这场对话读不回来,没有切回")
            return .notFound
        }
        let old = session
        let archived = old?.id
        if let old {
            do {
                try await sessions.store.flush(old)
            } catch {
                await sessions.retire(target)
                feed?.addNotice("没能写入会话记录,没有切回:对话照旧接着")
                return .notSaved
            }
        }
        // 从这里到接上切回的这一场之间不能有等待:一等待,这期间收下的输入就写进正要搁下的旧的一场,带不到
        // 切回的这场来。旧的一场等接上之后再搁下
        var lineage: [String: JSONValue] = ["resumed": .string(id)]
        if let archived { lineage["archived"] = .string(archived) }
        do {
            try target.append(.plugin(PluginRecord(type: VelaRecordType.ledgerResume.rawValue, data: .object(lineage))))
        } catch {
            DebugLog.write("切回的谱系记录没记上:\(error)")
        }
        feed?.reset()
        // 搁下的那场还没读的输入带过来,接在切回的这场自己遗留的没读输入(ADR-0033 第 1 节第 11 条)之后
        let carried = inbox
        adopt(target, backfill: .history)
        if let carried, let targetInbox = inbox { carryUnreadInputs(from: carried, to: targetInbox) }
        feed?.addNotice("已切回 \(Self.resumeTime(lastAt)) 的对话")
        restorePreparingRows()
        if let old { await sessions.retire(old) }
        if let inbox, hasQueued(inbox) { startRun(session: target, inbox: inbox) }
        return .done
    }

    /// 「已切回 12月15日 14:30 的对话」里的时刻(本地时区)
    public nonisolated static func resumeTime(_ date: Date) -> String { MessageTime.stamp(date) }

    // MARK: - 从这里另开一条对话(ADR-0059 第四批)

    /// 另开的结果
    public enum ForkOutcome: Sendable, Equatable {
        /// 已切到新开的那场
        case done
        /// 有运行在跑,或重新开始 / 手动压缩 / 切回还没做完:没开
        case busy
        /// 当前没有这场对话,或找不到那一轮的收尾(旧缓存里的行、还没关的轮)
        case notFound
        /// 会话记录写不进盘:什么都没换
        case notSaved
    }

    /// 从这里另开一条对话:以当前这场到那一轮为止的记录造一场新的对话,主 Agent 接着它记;原来那场原样留着,
    /// `/resume` 里切得回(做法照 DSH 的 `forkAt`:在轮尾按序号分叉,再打开新那场;分叉或建不出新那场时原来的一场不动)。
    /// 有运行在跑不做;判断之后当场占位,排进运行链(同切回、重新开始)
    public func forkDialogue(afterReply seq: Int) async -> ForkOutcome {
        guard !ledgerBusy else { return .busy }
        resumePending = true
        let work = enqueue { [weak self] () -> ForkOutcome in
            guard let self else { return .notFound }
            defer { self.resumePending = false }
            return await self.branchDialogue(afterReply: seq)
        }
        onResumeClaimed?()
        return await work.value
    }

    /// 那条回复之后的第一条关轮事件:分叉点(含边)。那一轮还没关的找不到
    nonisolated static func turnEnd(afterReply seq: Int, in events: [SessionEvent]) -> SessionSeq? {
        for event in events where event.seq.value >= seq {
            if case .turnEnd = event.data { return event.seq }
        }
        return nil
    }

    /// 分叉、写盘、切过去。新的一场建不出来、或哪一场写不进盘,就什么都不换
    private func branchDialogue(afterReply seq: Int) async -> ForkOutcome {
        guard let source = session, let boundary = Self.turnEnd(afterReply: seq, in: source.snapshotEvents()) else { return .notFound }
        guard let child = try? sessions.fork(source, boundary: boundary) else {
            feed?.addNotice("没能另开一条对话:对话照旧接着")
            return .notSaved
        }
        // 当前这场先写完盘再搁下;它写不进就什么都不换(新那场这时还没写过盘,撤掉不留文件)
        do {
            try await sessions.store.flush(source)
        } catch {
            sessions.store.remove(child.id)
            feed?.addNotice("没能写入会话记录,没有另开:对话照旧接着")
            return .notSaved
        }
        // 新的那场也写完盘:/resume 的清单、重启接回都按盘上的算。写不进就把它放下(文件若已写了一半,留给保留期清理)
        do {
            try await sessions.store.flush(child)
        } catch {
            await sessions.retire(child)
            feed?.addNotice("没能写入会话记录,没有另开:对话照旧接着")
            return .notSaved
        }
        do {
            try child.append(.plugin(PluginRecord(type: VelaRecordType.ledgerResume.rawValue,
                                                  data: .object(["forkedFrom": .string(source.id)]))))
        } catch {
            DebugLog.write("分叉的谱系记录没记上:\(error)")
        }
        // 从这里到接上新的这一场之间不能有等待(理由同重新开始):一等待,这期间收下的输入就写进正要搁下的旧的一场
        feed?.reset()
        let carried = inbox
        adopt(child, backfill: .history)
        if let carried, let childInbox = inbox { carryUnreadInputs(from: carried, to: childInbox) }
        feed?.addNotice("已从这里另开一条对话;原来的那场在 /resume 里")
        restorePreparingRows()
        await sessions.retire(source)
        if let inbox, hasQueued(inbox) { startRun(session: child, inbox: inbox) }
        return .done
    }
}

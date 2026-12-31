import AgentCore
import Foundation
import SessionCore

// 长期会话(ADR-0024 4.3):一场对话一条长住的会话日志,重启接回来;摘要连续失败提示;手动「重新开始」换一场。
// 放行记忆与状态块任务态按轮算(`MainAgentRunner+Desktop`),所以没有「隔 30 分钟清」的过渡(第 7 节)。

extension MainAgentRunner {
    /// 摘要连续失败几次提示用户一次(消息列表里一行系统提示;成功一次就重新数)。
    public static let summaryFailureNoticeThreshold = 3

    /// 「重新开始」的结果。
    public enum StartOverOutcome: Sendable, Equatable {
        /// 旧对话归档、另起一场
        case done
        /// 有运行在跑,没做(先停止再重新开始)
        case busy
        /// 当前这场对话没写完盘:什么都没换(否则重启接回的与刚才聊的对不上)
        case notSaved
    }

    /// 接上对话时消息列表回填多少
    enum Backfill {
        /// 启动:只上屏最近几行,不出压缩的分隔行
        case startup
        /// 切回旧对话:整本,带分隔行
        case history
    }

    /// 把一场对话当成当前的:建它的收件口,消息列表跟着它走。重启前收下的输入留在这场日志里,算见过
    /// (hub 重投同一条不再收);被打断的轮留下的批放回队首
    func adopt(_ session: SessionLog, backfill: Backfill) {
        following?.cancel()
        let inbox = SessionCore.AgentInbox(session: session, handle: sessions.inboxHandle)
        // 换对话换一份同意记忆(ADR-0025 第 9 节);压缩不经过这里
        if self.session?.id != session.id { permissions?.conversations.startConversation() }
        self.session = session
        self.inbox = inbox
        let events = session.snapshotEvents()
        for event in events {
            if case .agentInboxSpliced(let splice) = event.data { receivedIDs.formUnion(splice.inserted.map(\.id)) }
        }
        noticedFailureEnd = Self.alreadyNoticedStreak(in: events)
        // 接上之前落下的检查点不入账再报:落下当时报过(ADR-0024 4.9 第 2 条),漏掉的由保留期清理对账时补
        reportedCheckpoints = events.count
        following = ProjectionFollow(registry: sessions.registry, session: session, keys: [ChatProjection.key]) { [weak self] in
            self?.chatChanged()
        }
        do {
            try feed?.follow(session, chat: sessions.chatHandle, inbox: sessions.inboxHandle, registry: sessions.registry,
                             limit: backfill == .startup ? ChatFeed.seedMessageLimit : nil, dividers: backfill != .startup)
        } catch {
            DebugLog.write("消息列表跟不上一场对话:\(error)")
            feed?.addNotice("消息列表显示不出这场对话:\(error.localizedDescription)")
        }
        do {
            // 两份名单都放回:被打断的轮留下的;与读走了、这一步还没开就退出的(开轮的那一句是在轮开之前读走的,
            // 进程正好退在这个缝里,日志里没有开放的轮,补收尾够不着它)。已经入过账的不放回(收件口自己对账)
            try inbox.restoreInterrupted()
            try inbox.returnClaims()
        } catch {
            DebugLog.write("被打断的轮留下的输入没放回收件口:\(error)")
        }
    }

    /// 启动恢复(ADR-0033 第 11.6 节):接回最近一场有内容的对话。收件口里没读的输入留在原处,等两类 Agent 都接上了
    /// 再开始处理(`beginServing`)。排在运行链上:比它先点的「重新开始」「切回」先做,做了它就不用恢复了
    public func recover() async {
        await enqueue { [weak self] in await self?.restoreLatest() }.value
    }

    private func restoreLatest() async {
        guard session == nil, let latest = await sessions.latestDialogue() else { return }
        // 等着接回来的这段时间里已经有了当前的一场(这期间收下的输入新建了一场):那一场里没读的输入带过来
        let stray = session
        let carried = inbox
        restore(latest)
        if sessions.wasCutShort(latest.id), let asked = Self.lastTurnAsked(in: latest.snapshotEvents()) { onTurnCutShort?(asked) }
        if let stray, let carried, let current = inbox {
            carryUnreadInputs(from: carried, to: current)
            await sessions.retire(stray)
        }
    }

    /// 把一场已接回来的对话当成当前的(启动恢复用;切回走 `resume`)
    public func restore(_ session: SessionLog) {
        adopt(session, backfill: .startup)
    }

    /// 两类 Agent 都接上了:收件口里有排着的输入(重启前收下没读的,ADR-0033 第 1 节第 8 条)就开一次运行
    public func beginServing() {
        guard let session, let inbox, hasQueued(inbox) else { return }
        startRun(session: session, inbox: inbox)
    }

    /// 新落定的事情各处理一次:新落下的检查点报给组装根,摘要连续失败到了阈值提示一次。
    /// 在确定的时点调——每轮做完(`serve`)、手动压缩做完(`compactDialogue`)——消息列表的投影变了也调。
    /// 不能只靠后者:检查点消息本身不改列表的样子,列表为压缩变的那一次可能赶在检查点入账之前
    /// (那时读不到它,之后又再没有变更),空闲时的手动压缩就会一直不报,直到下一句对话
    func settleCompactionEvents() {
        guard let session else { return }
        let events = session.snapshotEvents()
        reportCheckpoints(in: events, of: session)
        noteCompactionFailures(in: events)
    }

    /// 消息列表的投影变了:一轮之中的压缩,列表变了就早报
    private func chatChanged() {
        settleCompactionEvents()
    }

    /// 压缩成功落下的检查点:`compaction/summary` 后面紧跟的那条替换进来的 `user/message`(ADR-0033 第 11.3 节)。
    /// 交出去的是存档要的几样:出处(会话 id + 事件序号)、原文、时刻
    private func reportCheckpoints(in events: [SessionEvent], of session: SessionLog) {
        var index = reportedCheckpoints
        var records: [CheckpointRecord] = []
        while index + 1 < events.count {
            guard case .compactionSummary = events[index].data,
                  case .userMessage(let message) = events[index + 1].data,
                  events[index + 1].surfaceOp != nil, events[index + 1].surfaceOp != .append else {
                index += 1
                continue
            }
            let checkpoint = events[index + 1]
            records.append(CheckpointRecord(journalID: session.id, ledgerSeq: checkpoint.seq.value,
                                            text: SessionRequestAssembly.text(of: message.content),
                                            recordedAt: Date(timeIntervalSince1970: Double(checkpoint.time) / 1000)))
            index += 2
        }
        reportedCheckpoints = index
        for record in records { onCheckpointRecorded?(record) }
    }

    /// 摘要连续失败达到阈值,消息列表里提示一次(ADR-0024 4.8);成功一次重新数。数的是「这一段末尾」连着几次失败,
    /// 一次可能连落两次(步边界的与请求超长后的强制压缩),所以到了阈值就提示,不要求恰好等于
    func noteCompactionFailures(in events: [SessionEvent]) {
        guard let end = Self.trailingFailureStreak(in: events), end > noticedFailureEnd else { return }
        var failures = 0
        for event in events.reversed() {
            guard case .compactionEnd(let data) = event.data else { continue }
            guard data.error != nil else { break }
            failures += 1
        }
        // 记号只在真的提示的那一次落下。没到阈值的那段不占记号:它的最早一条不变,占了之后同一段再失败就数不到阈值
        guard failures >= Self.summaryFailureNoticeThreshold else { return }
        noticedFailureEnd = end
        feed?.addNotice("对话太长,已连续 \(failures) 次没能整理成检查点;上下文快满时请求可能失败。"
            + "可以在菜单栏选「重新开始对话」另起一场(旧的归档,照常保留 30 天)")
    }

    /// 日志末尾那段连续的摘要失败:最早的一条压缩结束的序号;末尾没有失败(或没压缩过)为 nil
    static func trailingFailureStreak(in events: [SessionEvent]) -> Int? {
        var oldest: Int?
        for event in events.reversed() {
            guard case .compactionEnd(let data) = event.data else { continue }
            guard data.error != nil else { break }
            oldest = event.seq.value
        }
        return oldest
    }

    /// 接上对话时,这段连续失败已经提示过了就不再提示
    static func alreadyNoticedStreak(in events: [SessionEvent]) -> Int {
        guard let oldest = trailingFailureStreak(in: events) else { return 0 }
        var failures = 0
        for event in events.reversed() {
            guard case .compactionEnd(let data) = event.data else { continue }
            guard data.error != nil else { break }
            failures += 1
        }
        return failures >= summaryFailureNoticeThreshold ? oldest : 0
    }

    /// 重新开始(4.3 第 7 条):当前这场对话归档、另起一场;有运行在跑不做。
    /// 判断之后当场占位,整件事排进运行链——之后来的输入照常进收件口、开运行,但排在它后面、接着新的一场做,
    /// 重新开始不会被悄悄撤销
    public func startOver() async -> StartOverOutcome {
        guard !ledgerBusy else { return .busy }
        startOverPending = true
        let work = enqueue { [weak self] () -> StartOverOutcome in
            guard let self else { return .done }
            defer { self.startOverPending = false }
            return await self.restartDialogue()
        }
        onStartOverClaimed?()
        return await work.value
    }

    /// 换一场对话时,旧的一场收件口里还没读的输入带过去:这时没有运行在跑,两格里的都是没读的(换对话的间隙里来的话);
    /// 接在新的一场排队格的末尾,旧的那场里作废——换对话不该让用户刚说的话没了,也不该在切回旧的那场时再说一遍
    func carryUnreadInputs(from old: SessionCore.AgentInbox, to fresh: SessionCore.AgentInbox) {
        let unread = ((try? old.nextTurn) ?? []) + ((try? old.nextStep) ?? [])
        // 一句一句搬:先进新的一场,再从旧的那场里作废这一句。先清后搬的话,搬一半出错,那句就两头都没有了
        for message in unread {
            // 图在旧会话的目录里,跟着搬(同步做:换对话这一段不许有等待)
            let moved = Self.moving(message, load: { sessions.images.get($0, session: old.sessionID) },
                                    save: { try sessions.images.put($0, session: fresh.sessionID, name: $1) })
            do {
                try fresh.append(.nextTurn, moved)
                try old.remove(messageId: message.id)
            } catch {
                DebugLog.write("换对话时旧的一场没收完的输入没带过去(\(message.id)):\(error)")
                break
            }
        }
    }

    /// 当前这场对话先写完盘再搁下(文件留着,30 天内可切回),新建一场并记下谱系。
    /// 新的一场建不出来、或旧的写不进盘,就什么都不换
    private func restartDialogue() async -> StartOverOutcome {
        guard let fresh = try? sessions.create(kind: AgentSessions.dialogueKind, model: modelName) else {
            feed?.addNotice("没能新建会话记录,没有重新开始:对话照旧接着")
            return .notSaved
        }
        let old = session
        let archived = old?.id
        if let old {
            do {
                try await sessions.store.flush(old)
            } catch {
                sessions.store.remove(fresh.id) // 新的一场还没写过,不落盘
                feed?.addNotice("没能写入会话记录,没有重新开始:对话照旧接着")
                return .notSaved
            }
        }
        // 从这里到接上新的这一场之间不能有等待:一等待,这期间收下的输入就写进正要搁下的旧的一场,带不到
        // 新的一场来。旧的一场等接上之后再搁下
        var lineage: [String: JSONValue] = [:]
        if let archived { lineage["archived"] = .string(archived) }
        do {
            try fresh.append(.plugin(PluginRecord(type: VelaRecordType.ledgerRestart.rawValue, data: .object(lineage))))
        } catch {
            DebugLog.write("重新开始的谱系记录没记上:\(error)")
        }
        feed?.reset()
        let carried = inbox
        adopt(fresh, backfill: .startup)
        if let carried, let freshInbox = inbox { carryUnreadInputs(from: carried, to: freshInbox) }
        feed?.addNotice("已重新开始:旧的归档,照常保留 30 天")
        restorePreparingRows()
        if let old { await sessions.retire(old) }
        return .done
    }
}

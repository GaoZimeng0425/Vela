import AgentCore
import Foundation
import SessionCore

// 核对(设计报告第 4 节):先写新文件读回核对,通过才动旧文件。
// 旧边:rebuild 拼出的 Conversation → compactedForModel(keepingLatestObservations: 1)。
// 新边:SessionLog(seed 构造)→ deriveMessages()。
// 比对项:条数与逐条内容(工具参数按 JSON 值相等比、观察只保一条,是仅有的两处白名单);
// system 节点单独比;每条带戳回复按「折叠头 + 派生历史到该点」复原口径比(最后一次请求应全等);
// 收件口投影终态;调用与结果配对、轮步配对、压缩锁成对;头与文件一致;冷读重读相等;时刻非降序。
// 白名单命中次数都数出来记进报告;除此之外的差异就是缺陷。

enum SessionUpgradeVerifier {
    static func verify(group: UpgradeGroup, header: SessionHeader, log: SessionLog,
                       stagingRoot: URL) async -> (checks: [String: SessionUpgradeReport.Item.Result], notes: [String]) {
        var checks: [String: SessionUpgradeReport.Item.Result] = [:]
        var notes: [String] = []
        let events = log.snapshotEvents()

        checks["contiguous"] = events.enumerated().allSatisfy { $1.seq.value == $0 }
            ? .passed : .failed("事件序号不连续")

        let derived = (try? log.deriveMessages()) ?? []
        let history = compareHistory(oldItems: group.conversation.compactedForModel(keepingLatestObservations: 1),
                                     newMessages: derived, callNames: callNames(events))
        checks["modelHistory"] = history.result
        notes += history.notes

        // 白名单计数:观察只保一条(其余进 vela/observation 插件,不进模型历史)。
        let totalObservations = group.conversation.items.filter { if case .observation = $0 { return true }; return false }.count
        if totalObservations > 1 {
            notes.append("观察只保折叠视图里幸存的一条(白名单):\(totalObservations - 1) 条进 vela/observation 插件")
        }

        checks["system"] = systemCheck(group: group, events: events)
        let requests = requestsCheck(group: group, events: events)
        checks["requests"] = requests.result
        notes += requests.notes
        checks["pairs"] = pairsCheck(events)
        checks["inbox"] = inboxCheck(group: group, events: events)
        checks["structure"] = structureCheck(group: group, header: header, events: events, stagingRoot: stagingRoot)

        let rereread = await readBackCheck(stagingRoot: stagingRoot, sessionID: group.sessionID,
                                           events: events, header: header, log: log)
        checks["readBack"] = rereread
        return (checks, notes)
    }

    /// 读一份暂存的已存储日志(走与运行时同一条读法:open(.read) → read)。
    static func readStoredEvents(stagingRoot: URL, sessionID: String) async throws -> [SessionEvent] {
        let persistence = try JSONLSessionPersistence(root: stagingRoot)
        let handle = try await persistence.open(sessionID, access: .read)
        defer { Task { try? await handle.close() } }
        return try await handle.read()
    }

    // MARK: - 模型历史

    private static func textOf(_ blocks: [ContentBlock]) -> String {
        blocks.compactMap { if case .text(let text) = $0 { return text.text }; return nil }.joined()
    }

    private static func callNames(_ events: [SessionEvent]) -> [String: String] {
        var names: [String: String] = [:]
        for event in events {
            if case .toolCall(let data) = event.data { names[data.callId] = data.name }
        }
        return names
    }

    /// 旧模型视图 vs 新派生历史,逐条按序。返回 (结论, 白名单计数说明)。
    static func compareHistory(oldItems: [ConversationItem], newMessages: [SessionMessage],
                               callNames: [String: String]) -> (result: SessionUpgradeReport.Item.Result, notes: [String]) {
        // 旧边跳过「空文本且无调用」的回复(DSH 派生历史跳过它们,surface.ts:137-143;本机数据 0 条)。
        var skippedEmpty = 0
        let old = oldItems.filter { item in
            if case .assistant(let message) = item, message.text.isEmpty, message.calls.isEmpty {
                skippedEmpty += 1
                return false
            }
            return true
        }
        let new = newMessages.filter { $0.role != "system" }
        var notes: [String] = []
        if skippedEmpty > 0 {
            notes.append("空文本且无调用的回复按新格式的派生规则跳过(防御性白名单):\(skippedEmpty) 条")
        }
        guard old.count == new.count else {
            return (.failed("条数不等:旧 \(old.count) 新 \(new.count)"), notes)
        }
        var argumentsRewritten = 0
        for (index, pair) in zip(old, new).enumerated() {
            if let failure = comparePair(pair.0, pair.1, callNames: callNames, index: index, countArguments: &argumentsRewritten) {
                return (.failed(failure), notes)
            }
        }
        if argumentsRewritten > 0 {
            notes.append("工具参数已字符串化,按 JSON 值相等比(白名单):\(argumentsRewritten) 个调用")
        }
        return (.passed, notes)
    }

    /// 单条比对;返回失败说明或 nil。`countArguments` 统计参数重序列化的调用数(白名单命中)。
    static func comparePair(_ old: ConversationItem, _ new: SessionMessage, callNames: [String: String],
                            index: Int, countArguments: inout Int) -> String? {
        let position = "第 \(index) 条"
        switch (old, new) {
        case (.user(let text), .user(let message)):
            if text != textOf(message.content) { return "\(position) user 正文不等" }
        case (.observation(let observation), .user(let message)):
            if observation.text != textOf(message.content) { return "\(position) 观察正文不等" }
        case (.assistant(let message), .assistant(let derived)):
            if message.text != textOf(derived.content) { return "\(position) assistant 正文不等" }
            let blocks = derived.content.compactMap { block -> ToolCallBlock? in
                if case .toolCall(let call) = block { return call }
                return nil
            }
            guard blocks.count == message.calls.count else {
                return "\(position) assistant 调用数不等:旧 \(message.calls.count) 新 \(blocks.count)"
            }
            for (oldCall, block) in zip(message.calls, blocks) {
                if oldCall.id != block.id || oldCall.name != block.name {
                    return "\(position) 调用身份不等:\(oldCall.id) vs \(block.id)"
                }
                // 唯一白名单差异:参数存模型原样的字符串,旧格式存结构化参数;按 JSON 值相等比。
                if AgentCore.JSONValue.parse(block.arguments) != oldCall.arguments {
                    return "\(position) 调用 \(oldCall.id) 参数按 JSON 值也不相等"
                }
                countArguments += 1
            }
        case (.toolResult(let callID, let name, let result), .tool(let message)):
            if callID != message.source.callId { return "\(position) tool result 的 callId 不等" }
            if let callName = callNames[callID], callName != name {
                return "\(position) 工具名不等:\(name) vs \(callName)"
            }
            if result.ok == (message.isError == true) { return "\(position) ok/isError 不一致" }
            if result.detail != textOf(message.content) { return "\(position) 工具结果正文不等" }
        // effect 与截图文件名在 meta 里,不进模型内容,忽略(设计报告第 4 节)。
        default:
            return "\(position) 角色对不上:旧 \(roleName(old)) 新 \(new.role)"
        }
        return nil
    }

    private static func roleName(_ item: ConversationItem) -> String {
        switch item {
        case .user, .userWithImages: "user"
        case .observation: "observation"
        case .assistant: "assistant"
        case .toolResult: "tool-result"
        }
    }

    // MARK: - system

    private static func systemCheck(group: UpgradeGroup, events: [SessionEvent]) -> SessionUpgradeReport.Item.Result {
        // 节点 0 的 system/message 文本 == 本账最后一条 request 行的 system(每本账内 system 零变化,应全等)。
        var lastSystem: String?
        for entry in group.conversation.entries {
            if case .request(let config) = entry.kind { lastSystem = config.system }
        }
        let actual = events.compactMap { event -> String? in
            if case .systemMessage(let data) = event.data { return textOf(data.message.content) }
            return nil
        }.last ?? ""
        return (lastSystem ?? "") == actual
            ? .passed
            : .failed("system 节点与最后一条 request 行的 system 不等")
    }

    // MARK: - 按戳复原(进阶)

    private static func requestsCheck(group: UpgradeGroup, events: [SessionEvent]) -> (result: SessionUpgradeReport.Item.Result, notes: [String]) {
        var stamped: [(seq: Int, segment: String, sentSeqs: [Int])] = []
        for entry in group.conversation.entries {
            guard let stamp = entry.requestStamp, case .item(.assistant, _) = entry.kind else { continue }
            stamped.append((entry.seq, group.segmentOfLedgerSeq[entry.seq] ?? "", stamp.sentSeqs))
        }
        guard !stamped.isEmpty else { return (.passed, []) }
        var failures: [String] = []
        var notes: [String] = []
        var comparedRequests = 0
        var missingObservations = 0
        for stamp in stamped {
            let replyID = "legacy:\(stamp.segment):\(stamp.seq)"
            guard let replyEvent = events.first(where: { event in
                if case .assistantMessage(let data) = event.data, data.message.id == replyID { return true }
                return false
            }) else {
                failures.append("回复 #\(stamp.seq) 找不到对应的 assistant/message 事件")
                continue
            }
            guard let oldRequest = try? group.conversation.restoredRequest(forReplySeq: stamp.seq) else {
                failures.append("回复 #\(stamp.seq) 按旧记录复原不了当时的请求")
                continue
            }
            // restoredRequest 的条目与请求戳的发出序号一一对应,观察按「是否幸存」决定跳不跳。
            let sentItems = Array(zip(stamp.sentSeqs, oldRequest.items))
            let prefix = Array(events[0..<replyEvent.seq.value])
            guard let foldedHeader = foldRequestHeader(prefix) else {
                failures.append("回复 #\(stamp.seq) 之前没有 request/header")
                continue
            }
            guard let nodes = try? foldSurface(prefix) else {
                failures.append("回复 #\(stamp.seq) 的前缀折不出 surface")
                continue
            }
            let allMessages = nodes.nodes.compactMap { deriveEventMessage(events[$0.value]) }
            let systemText = allMessages.first { if case .system = $0 { return true }; return false }
                .map { textOf($0.content) } ?? ""
            if systemText != oldRequest.system {
                failures.append("回复 #\(stamp.seq) 的 system 不等")
            }
            let expectedTools = oldRequest.tools.map(SessionUpgradePlanner.toolSchema)
            if (foldedHeader.tools ?? []) != expectedTools {
                failures.append("回复 #\(stamp.seq) 的工具清单不等")
            }
            let items = requestsItemsCheck(oldItems: sentItems,
                                           newMessages: allMessages.filter { $0.role != "system" },
                                           callNames: callNames(events),
                                           survivorSeq: group.survivorObservationSeq)
            if let failure = items.failure { failures.append("回复 #\(stamp.seq):\(failure)") }
            comparedRequests += 1
            missingObservations += items.skippedCount
        }
        if comparedRequests > 0 {
            notes.append("按戳复原口径核对了 \(comparedRequests) 条带戳回复")
        }
        if missingObservations > 0 {
            notes.append("按戳复原里跳过的条目(观察缺失与空回复,白名单):\(missingObservations) 条")
        }
        if failures.isEmpty { return (.passed, notes) }
        return (.failed(failures.joined(separator: "; ")), notes)
    }

    private static func requestsItemsCheck(oldItems: [(seq: Int, item: ConversationItem)],
                                           newMessages: [SessionMessage],
                                           callNames: [String: String],
                                           survivorSeq: Int?) -> (failure: String?, skippedCount: Int) {
        var argumentsRewritten = 0
        var skipped = 0
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldItems.count || newIndex < newMessages.count {
            // 旧观察只有幸存的那条转成了 user/message;其余进了插件,不在派生历史里,跳过(白名单)。
            if oldIndex < oldItems.count, case .observation = oldItems[oldIndex].item,
               oldItems[oldIndex].seq != survivorSeq {
                oldIndex += 1
                skipped += 1
                continue
            }
            // 「空文本且无调用」的回复与 compareHistory 同一条规则:新格式派生历史跳过它,不计入。
            if oldIndex < oldItems.count, case .assistant(let message) = oldItems[oldIndex].item,
               message.text.isEmpty, message.calls.isEmpty {
                oldIndex += 1
                skipped += 1
                continue
            }
            guard oldIndex < oldItems.count, newIndex < newMessages.count else {
                return ("条目数对不上:旧还剩 \(oldItems.count - oldIndex) 新还剩 \(newMessages.count - newIndex)", skipped)
            }
            if let failure = comparePair(oldItems[oldIndex].item, newMessages[newIndex], callNames: callNames,
                                         index: oldIndex, countArguments: &argumentsRewritten) {
                return (failure, skipped)
            }
            oldIndex += 1
            newIndex += 1
        }
        return (nil, skipped)
    }

    // MARK: - 配对与结构

    /// 事件级配对核对(设计报告第 4 节「序号连续之外还该核的」):调用与结果互配、assistant 内容块
    /// 有对应 tool/call、无悬空引用、轮步开合配对且编号单调、压缩锁成对(有 start 没 end 是崩溃,
    /// 照 DSH 容忍;有 end 没 start 才拒)。
    static func pairsCheck(_ events: [SessionEvent]) -> SessionUpgradeReport.Item.Result {
        var calls: [String: (turn: Int, step: Int, seq: Int)] = [:]
        var appendResults: [String: Int] = [:]
        var assistantBlocks: [String: Int] = [:]
        var lastTurn = 0
        var openTurn: Int?
        var lastStep = 0
        var openStep: (turn: Int, step: Int)?
        var openCompactions: Set<String> = []
        var closedCompactions: Set<String> = []
        func fail(_ reason: String) -> SessionUpgradeReport.Item.Result { .failed(reason) }
        for event in events {
            switch event.data {
            case .assistantMessage(let data):
                for block in data.message.content {
                    if case .toolCall(let call) = block { assistantBlocks[call.id, default: 0] += 1 }
                }
            case .toolCall(let data):
                if calls[data.callId] != nil { return fail("tool/call 重复:\(data.callId)") }
                calls[data.callId] = (data.turn, data.step, event.seq.value)
            case .toolResult(let data):
                let callId = data.message.source.callId
                guard let owner = calls[callId] else { return fail("悬空的 tool/result:\(callId) 前面没有调用") }
                if owner.seq >= event.seq.value { return fail("tool/result 的调用不在更早位置:\(callId)") }
                if owner.turn != data.turn || owner.step != data.step {
                    return fail("tool/result 的轮步与调用不一致:\(callId)")
                }
                if event.surfaceOp == .append { appendResults[callId, default: 0] += 1 }
            case .turnStart(let data):
                if openTurn != nil { return fail("turn/start 出现在上一轮关掉之前") }
                guard data.turn == lastTurn + 1 else { return fail("轮号不单调:\(data.turn) 排在 \(lastTurn) 后") }
                lastTurn = data.turn
                openTurn = data.turn
                lastStep = 0
                openStep = nil
            case .turnEnd(let data):
                guard openTurn == data.turn else { return fail("turn/end 与开放的轮不配对:\(data.turn)") }
                if openStep != nil { return fail("turn/end 时还有开放的步") }
                openTurn = nil
            case .stepStart(let data):
                guard openTurn == data.turn else { return fail("step/start 不在任何开放的轮里") }
                guard data.step == lastStep + 1 else { return fail("步号不单调:\(data.step) 排在 \(lastStep) 后") }
                lastStep = data.step
                openStep = (data.turn, data.step)
            case .stepEnd(let data):
                guard openStep?.turn == data.turn, openStep?.step == data.step else {
                    return fail("step/end 与开放的步不配对:\(data.turn)/\(data.step)")
                }
                openStep = nil
            case .compactionStart(let data):
                openCompactions.insert(data.compactionId)
            case .compactionEnd(let data):
                guard openCompactions.contains(data.compactionId) else {
                    return fail("compaction/end 找不到它的 start:\(data.compactionId)")
                }
                openCompactions.remove(data.compactionId)
                closedCompactions.insert(data.compactionId)
            default:
                break
            }
        }
        for (callId, _) in calls where appendResults[callId] != 1 {
            return fail("调用 \(callId) 的 append 结果恰有一个,实际 \(appendResults[callId] ?? 0)")
        }
        for (callId, _) in appendResults where calls[callId] == nil {
            return fail("结果 \(callId) 找不到它的调用")
        }
        for (callId, _) in assistantBlocks where calls[callId] == nil {
            return fail("assistant 内容里的调用 \(callId) 没有对应的 tool/call 事件")
        }
        for (callId, count) in assistantBlocks where count != 1 {
            return fail("assistant 内容里的调用 \(callId) 出现了 \(count) 次")
        }
        if openTurn != nil { return fail("日志结束时还有开放的轮") }
        // 有 start 没 end:压到一半崩溃,DSH 能认出来,不挡转换(docs/subsystems/compaction.zh.md:9-25)。
        return .passed
    }

    /// 只跑事件级核对(在途提交的场没有完整旧账可比)。
    static func verifyPairsOnly(_ events: [SessionEvent]) -> SessionUpgradeReport.Item.Result {
        pairsCheck(events)
    }

    private static func inboxCheck(group: UpgradeGroup, events: [SessionEvent]) -> SessionUpgradeReport.Item.Result {
        var state = InboxProjectionState()
        let projection = InboxProjection()
        for event in events {
            do {
                state = try projection.apply(state, event: event)
            } catch {
                return .failed("收件口投影折不过:\(error)")
            }
        }
        // 未读旁注(各段行序 + 孤儿)按发出顺序留在 next-turn。
        var expected: [String] = []
        for (note, _) in group.allNotes where !group.readInputIDs.contains(note.id) {
            expected.append(note.id)
        }
        let queued = state.queues.nextTurn.map(\.id)
        if queued != expected {
            return .failed("next-turn 与未读旁注不一致:\(queued) vs \(expected)")
        }
        // 已读旁注的 id 都能在日志里找到同 id 的 user/message;被作废的(没有读走条目)只要求不在队列里。
        var readItemIDs = Set<String>()
        for lines in group.segmentLines {
            for line in lines {
                if case .item(let record) = line.entry, let id = record.inboxId { readItemIDs.insert(id) }
            }
        }
        let userMessageIDs = Set(events.compactMap { event -> String? in
            if case .userMessage(let message) = event.data { return message.id }
            return nil
        })
        for (note, _) in group.allNotes where group.readInputIDs.contains(note.id) {
            if readItemIDs.contains(note.id) {
                if !userMessageIDs.contains(note.id) {
                    return .failed("已读旁注没有对应的 user/message:\(note.id)")
                }
            } else if queued.contains(note.id) {
                return .failed("已作废的旁注还留在收件口:\(note.id)")
            }
        }
        return .passed
    }

    private static func structureCheck(group: UpgradeGroup, header: SessionHeader, events: [SessionEvent],
                                       stagingRoot: URL) -> SessionUpgradeReport.Item.Result {
        guard header.id == group.sessionID, header.version == SESSION_FORMAT_VERSION,
              header.createdAt == group.createdAt else {
            return .failed("会话头与旧记录不一致(id/version/createdAt)")
        }
        let file = stagingRoot.appendingPathComponent("\(group.sessionID)\(UpgradePaths.journalSuffix)")
        guard FileManager.default.fileExists(atPath: file.path) else {
            return .failed("暂存文件不存在:\(file.lastPathComponent)")
        }
        var lastTime: Int64 = -1
        for event in events {
            guard event.time >= lastTime else {
                return .failed("事件时刻降序:\(event.type) @\(event.seq)")
            }
            lastTime = event.time
        }
        return .passed
    }

    private static func readBackCheck(stagingRoot: URL, sessionID: String, events: [SessionEvent],
                                      header: SessionHeader, log: SessionLog) async -> SessionUpgradeReport.Item.Result {
        do {
            let reread = try await readStoredEvents(stagingRoot: stagingRoot, sessionID: sessionID)
            guard reread == events else { return .failed("重读的事件与写入的不一致") }
            let replayed = try SessionLog(id: sessionID, seed: reread, header: header)
            let derived = try replayed.deriveMessages()
            guard derived == (try log.deriveMessages()) else {
                return .failed("重读后再折叠的派生历史与首次不一致")
            }
            return .passed
        } catch {
            return .failed("重读失败:\(error)")
        }
    }
}

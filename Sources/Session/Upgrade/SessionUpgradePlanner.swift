import Foundation
import AgentCore
import SessionCore

// 逐行 → 事件的规划(设计报告第 3 节的全部规则)。纯规划:不改盘、不改任何共享状态,
// 产出事件计划(seq 由落位下标决定),校验交给下一步的 SessionLog 种子构造。
//
// 轮与步的推断(设计报告 3.9):轮 = 运行,每个带账条目的段一轮(同一次运行的压缩段并进同一轮,
// 手动压缩段不包轮);步 = 每条 assistant 条目开一步,一步 = [步界读入的 user][幸存观察][该步的
// request 行转出的 header/system][assistant/message][tool/call×][tool/result×] → step/end。
// 轮界歧义(插队读在「没有工具调用的回复之后」):旁注在 steer 槽的算同一轮,follow-up 槽的算新的一轮。
//
// 步内的落位顺序照 DSH(设计报告 3.0):step/start → system/message → user/message → request/header →
// request/context → 请求尾部插件 → assistant/message → tool/call + tool/result → 收件口 splice → step/end。
// 旧账里 system 藏在 request 行(user 之后),转换时按 DSH 顺序提到 user 前——这是唯一的重排,
// 其余一切按行序落位。步内的行先攒进步缓冲,关步时按这个顺序落位;压缩记录直接落位(检查点要引用
// 它们落位后的序号),瘦身短版进缓冲保持行序。
//
// 崩溃留下的开放轮:转换出该段前缀事件后,复用 SessionCore 的 interruptedTurnClosers 补悬空
// tool/result、step/end、turn/end{interrupted};rebuild 补的收尾条目(以及下一段开头、第一条 user
// 之前错位记下的同款条目)属于上一轮,先落位、再补上一轮的关步与关轮。

/// 规划出的一条事件。seq 由它在数组里的下标决定(连续性契约);`ledgerSeq` 是产消息事件对应的账序号,
/// 仅供规划期的 surface 簿记,不进事件本身。
struct UpgradePlannedEvent {
    var data: SessionEventData
    var surfaceOp: SurfaceOp?
    var sourceEventSeqs: [SessionSeq]?
    var time: Int64
    var ledgerSeq: Int?
}

enum SessionUpgradePlanner {
    struct Plan {
        let header: SessionHeader
        let events: [UpgradePlannedEvent]
        let warnings: [String]
    }

    static func plan(group: UpgradeGroup) throws -> Plan {
        let run = PlanRun(group: group)
        try run.run()
        return Plan(header: run.header, events: run.events, warnings: run.warnings)
    }

    /// 手动压缩段:有账、非同一次运行续段、没有 append 条目、没有请求配置,只有压缩记录与替换条目
    /// (设计报告 3.6:手动压缩段不包轮,压缩事件的 turn 为 null)。
    static func isManualCompactionSegment(_ parsed: SessionJournal.ParsedSession) -> Bool {
        guard parsed.hasLedger, !parsed.continuesSameRun else { return false }
        var hasAppendItem = false
        var hasRequest = false
        var hasCompaction = false
        for entry in parsed.ledger {
            switch entry.kind {
            case .item(_, .append): hasAppendItem = true
            case .request: hasRequest = true
            case .compactionStart, .compactionSummary, .compactionEnd: hasCompaction = true
            case .item: break
            }
        }
        return !hasAppendItem && !hasRequest && hasCompaction
    }

    /// 段开头、第一条普通条目之前的错位条目行下标(rebuild 补的收尾条目在下一次运行开头补记进会话记录,
    /// 设计报告 3.9:它们属于上一轮)。替换条目与工具结果算错位,第一条 user/观察/assistant 停。
    static func leadingCarryOverIndices(_ lines: [JournalLine]) -> [Int] {
        var indices: [Int] = []
        for (index, line) in lines.enumerated() {
            switch line.entry {
            case .sessionStart, .continuation:
                continue
            case .item(let record):
                if record.mark != nil && record.mark != .append {
                    indices.append(index)
                    continue
                }
                if case .toolResult = record.item {
                    indices.append(index)
                    continue
                }
                return indices
            default:
                return indices
            }
        }
        return indices
    }

    // MARK: - 行 → 事件的具体规则

    /// 收尾原因映射(设计报告 3.9;2026-12-18 拍板:denied/interrupted → aborted(user),
    /// step-limit/stuck 走扩展口,truncated → max-tokens,failed → error(UNKNOWN),done → completed)。
    static func turnEndReason(_ end: JournalEntry.SessionEnd) -> SessionCore.TurnEndReason {
        switch end.outcome {
        case .done, .empty, .rewritten:
            return .completed
        case .denied, .interrupted:
            return .aborted(reason: .user)
        case .stepLimit:
            return .unknown(kind: "step-limit", fields: .object(["kind": .string("step-limit")]))
        case .stuck:
            return .unknown(kind: "stuck", fields: .object(["kind": .string("stuck")]))
        case .truncated:
            return .maxTokens
        case .failed:
            return .error(LlmFailure(message: end.reason ?? "", code: "UNKNOWN"))
        }
    }

    /// 旧 TokenUsage → 新(设计报告 3.1:input→inputTokens、output→outputTokens、
    /// cachedInput→cacheReadTokens、reasoningOutput→reasoningTokens、total→totalTokens)。
    static func usage(_ old: AgentCore.TokenUsage) -> SessionCore.TokenUsage {
        SessionCore.TokenUsage(inputTokens: old.input, outputTokens: old.output,
                               totalTokens: old.total, cacheReadTokens: old.cachedInput,
                               reasoningTokens: old.reasoningOutput)
    }

    /// ToolSpec → ToolSchema,参数形状照 `OpenAICompatibleClient.toolsArray` 拼的那份
    /// (设计报告 3.8;该函数在 Provider 模块,Session 不依赖它,这里复制十几行)。
    static func toolSchema(_ spec: ToolSpec) -> ToolSchema {
        var properties: [String: SessionCore.JSONValue] = [:]
        for parameter in spec.parameters {
            properties[parameter.name] = .object([
                "type": .string(parameter.type),
                "description": .string(parameter.description),
            ])
        }
        let parameters = JSONValue.object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(spec.parameters.filter(\.required).map { .string($0.name) }),
        ])
        return ToolSchema(name: spec.name, description: spec.description, parameters: parameters)
    }

    /// user 条目的消息来源(设计报告 3.1):挂钩加的话 → vela/hook;带旁注的按原文认来源
    /// (人话 → user,事件 → vela/event);不带旁注的开场输入(任务说明)→ user。
    static func userSource(record: ItemRecord, text: String) -> MessageSource {
        if let hook = record.hook {
            return .unknown(kind: "vela/hook", fields: .object([
                "kind": .string("vela/hook"), "hook": .string(hook),
            ]))
        }
        guard let inboxId = record.inboxId else { return .user }
        if ChatFeed.said(in: text) != nil { return .user }
        if let label = EventInputLabel.parse(text), !label.source.isPerson {
            return .unknown(kind: "vela/event", fields: .object([
                "kind": .string("vela/event"), "input": .string(inboxId), "feed": .string(label.source.rawValue),
            ]))
        }
        return .user
    }

    /// 旁注的来源按 note.source(设计报告 3.7)。
    static func noteSource(_ source: ChatFeed.Source, id: String) -> MessageSource {
        switch source {
        case .voice, .text:
            return .user
        case .task, .webhook, .schedule:
            return .unknown(kind: "vela/event", fields: .object([
                "kind": .string("vela/event"), "input": .string(id), "feed": .string(source.rawValue),
            ]))
        }
    }

    /// 确定性消息 id(设计报告第 6 节默认 3):`legacy:<段id>:<账序号>`;没有账序号的旧记录用行号兜底。
    static func legacyMessageID(_ segmentID: String, ledgerSeq: Int?, lineIndex: Int) -> String {
        if let ledgerSeq { return "legacy:\(segmentID):\(ledgerSeq)" }
        return "legacy:\(segmentID):j\(lineIndex)"
    }

    /// 收件口 splice 的目标固定 next-turn(设计报告 3.7 的既定口径,含 steer 槽的旁注)。
    static let inboxTarget = InboxTarget.nextTurn

    /// Codable 载荷 → JSONValue(防御性行型的插件载荷)。
    static func pluginPayload<T: Encodable>(_ value: T) throws -> SessionCore.JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// 插件事件计划(载荷是 JSON 对象)。
    static func pluginEvent(_ type: VelaUpgradePluginType, _ payload: SessionCore.JSONValue, time: Int64 = 0) -> UpgradePlannedEvent {
        UpgradePlannedEvent(data: .plugin(PluginRecord(type: type.rawValue, data: payload)),
                            surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: nil)
    }

    /// 被盖序号在当前 surface 节点表里是否构成一段连续区间(设计报告 3.6 表 #1:replace 是连续闭区间)。
    static func contiguousRun(_ seqs: [Int], in nodes: [Int]) -> Bool {
        guard !seqs.isEmpty else { return false }
        let indices = seqs.compactMap { nodes.firstIndex(of: $0) }
        guard indices.count == seqs.count, let low = indices.min(), let high = indices.max() else { return false }
        return indices == Array(low...high)
    }

    /// 检查点正文:留底记录之后紧跟的替换条目就是检查点(appendReplacement 的落账顺序),取它的文本。
    static func lookaheadCheckpointText(lines: [JournalLine], from index: Int) -> String? {
        guard index + 1 < lines.count else { return nil }
        // 检查点紧跟留底记录(appendReplacement 的落账顺序);中间夹了别的行(如旁注)时往前找到
        // 下一条压缩记录为止,取这段里第一条带替换标记的 user 条目。
        for line in lines[(index + 1)...] {
            switch line.entry {
            case .item(let record):
                if let mark = record.mark, mark != .append, case .user(let text) = record.item { return text }
                return nil
            case .ledgerRecord:
                // 下一条压缩记录(或请求配置)先到:留底与检查点之间没有检查点。
                return nil
            default:
                continue
            }
        }
        return nil
    }

    /// 规划期自己的错误(只描述「这份数据不该长这样」;转换失败一场不影响其余)。
    enum ConversionError: Error, CustomStringConvertible {
        /// assistant/message 的替换表达不了:替换必须带 sourceEventSeqs 盖住被遮节点,
        /// 而 assistant/message 禁带引用(DSH 结构如此,surface.ts 与 SessionSurface 的校验一致)。
        /// 对应设计报告 3.6「会不等的情形」之外的一条死路:崩溃残留的悬空调用作废替换(3.9)。
        case assistantReplacement(ledgerSeq: Int?)
        case unexpectedReplacement

        var description: String {
            switch self {
            case .assistantReplacement:
                return "崩溃残留的悬空调用在新格式里表达不了,原样保留"
            case .unexpectedReplacement:
                return "替换条目的形状不该出现"
            }
        }
    }

    // MARK: - 规划运行

    final class PlanRun {
        let group: UpgradeGroup
        private(set) var events: [UpgradePlannedEvent] = []
        private(set) var warnings: [String] = []
        private(set) lazy var header = SessionHeader(version: SESSION_FORMAT_VERSION,
                                                     id: group.sessionID,
                                                     createdAt: group.createdAt,
                                                     vela: group.vela)

        // surface 簿记(镜像 SessionSurface 的折叠状态:替换定位与被盖清单核对都要用它)
        private var surfaceNodes: [Int] = []
        private var surfaceSeqOfEntry: [Int: Int] = [:]
        private var turnStepOfEntry: [Int: (turn: Int, step: Int)] = [:]
        private var modelOfEntry: [Int: String] = [:]
        /// 已落位工具结果的 meta(瘦身短版替换只许改内容,其余字段必须与被盖节点一致)
        private var metaOfEntry: [Int: SessionCore.JSONValue] = [:]
        /// 已落位消息事件的消息 id(按账序号):瘦身短版的替换必须连消息 id 都与被盖节点一致,
        /// 否则追加期校验(assertToolResultRewrite 除 content 外逐字段相等)会拒。
        private var messageIDOfEntry: [Int: String] = [:]

        // 轮与步
        private var turn = 0
        private var step = 0
        private var turnOpen = false
        private var turnEndLine: JournalLine?
        private var turnCallOwners: [String: (turn: Int, step: Int)] = [:]
        private var buffer: StepBuffer?
        /// 已落位内容、还没关的步(step/end 由关轮或 interruptedTurnClosers 补)
        private var pendingStepEnd: (turn: Int, step: Int, time: Int64)?
        private var pendingTurnStartTime: Int64?

        // 压缩
        private var compactionContext: (compactionId: String, turn: Int?, startEventSeq: Int)?
        private var pendingSummaries: [Int: (covered: [Int], eventSeq: Int)] = [:]

        // 请求侧
        private var headerCount = 0
        private var lastCanonicalHeader: EpochHeader?
        private var currentSystem: String?
        private var systemEventSeq: Int?
        private var contextWritten = false
        private var segmentHasRequest = false

        // 收件口与旁注
        private var nextTurnCount = 0
        private var notesByID: [String: JournalEntry.InboxNote] = [:]

        // rebuild 补的收尾条目(不在任何段的会话记录里)
        private var pendingFillers: [LedgerEntry]

        init(group: UpgradeGroup) {
            self.group = group
            self.pendingFillers = group.fillerEntries
        }

        // MARK: 主流程

        func run() throws {
            for (index, segmentID) in group.segmentIDs.enumerated() {
                let lines = group.segmentLines[index]
                let parsed = group.parses[index]
                let sameRun = index > 0 && parsed.continuesSameRun
                let manual = SessionUpgradePlanner.isManualCompactionSegment(parsed)
                let normal = parsed.hasLedger && !manual
                segmentHasRequest = false
                let carryIndices = SessionUpgradePlanner.leadingCarryOverIndices(lines)
                if !sameRun {
                    if turnOpen {
                        // 错位条目先落位进上一轮(下一段开头、第一条 user 之前),再关上一轮(设计报告 3.9)。
                        try emitCarryOver(lines: lines, indices: carryIndices, segmentID: segmentID)
                        try closeOpenTurn()
                    } else if !carryIndices.isEmpty {
                        warnings.append("段开头有错位条目但没有开放的轮可挂,照常落位:\(segmentID)")
                        try emitCarryOver(lines: lines, indices: carryIndices, segmentID: segmentID)
                    }
                    if normal {
                        // 轮在段起点打开(时刻取该段 session-start 行);marker 插件行落位之后才轮到它。
                        if let first = lines.first {
                            pendingTurnStartTime = UpgradeGroup.epochMilliseconds(first.timestamp)
                        }
                    }
                }
                try walk(lines: lines, segmentID: segmentID, skip: Set(carryIndices), manualCompaction: manual)
                pendingTurnStartTime = nil
            }
            // 链尾:补的收尾条目属于最后一轮,先落位再关轮。
            if turnOpen {
                try closeOpenTurn()
            }
            // 孤儿旁注并进日志尾(设计报告第 2 节第 6 步;数据 0,防御性)。
            for (note, time) in group.orphanNotes {
                guard !group.readInputIDs.contains(note.id) else { continue }
                emitSplice(note: note, time: time)
            }
        }

        private func walk(lines: [JournalLine], segmentID: String, skip: Set<Int>, manualCompaction: Bool) throws {
            for (index, line) in lines.enumerated() {
                if skip.contains(index) { continue }
                let time = UpgradeGroup.epochMilliseconds(line.timestamp)
                // 轮/start 落在段内第一行实质内容之前(marker 插件行之后);时刻取段首各行的最大值
                // (marker 行排在 session-start 之后,取最早一行会让轮起点倒序)。
                if pendingTurnStartTime != nil, Self.isSegmentPreamble(line) {
                    pendingTurnStartTime = max(pendingTurnStartTime ?? 0, time)
                }
                if let start = pendingTurnStartTime, !Self.isSegmentPreamble(line) {
                    pendingTurnStartTime = nil
                    openTurn(at: start)
                }
                switch line.entry {
                case .sessionStart, .continuation:
                    break
                case .ledgerRestart(let restart):
                    var payload: [String: SessionCore.JSONValue] = [:]
                    if let archived = restart.archived { payload["archived"] = .string(archived) }
                    emitPlugin(.ledgerRestart, .object(payload), time: time)
                case .ledgerResume(let resume):
                    // resumed 保留段 id 原样(切回到哪一段;映射成会话 id 会指向本场自己),
                    // archived 映射成旧账转出的会话 id(设计报告 3.1)。
                    var payload: [String: SessionCore.JSONValue] = ["resumed": .string(resume.resumed)]
                    if let archived = resume.archived { payload["archived"] = .string(archived) }
                    emitPlugin(.ledgerResume, .object(payload), time: time)
                case .item(let record):
                    try handleItem(record, lineIndex: index, time: time, segmentID: segmentID)
                case .ledgerRecord(let entry):
                    try handleLedgerRecord(entry, index: index, lines: lines, time: time,
                                           segmentID: segmentID, manualCompaction: manualCompaction)
                case .gate(let decision):
                    handleGate(decision, time: time)
                case .inboxNote(let note):
                    handleNote(note, time: time)
                case .inboxDiscard(let discard):
                    handleDiscard(discard, time: time)
                case .utterance(let said):
                    handleLoosePlugin(.utterance, payload: (try? SessionUpgradePlanner.pluginPayload(said)) ?? SessionCore.JSONValue.null, time: time)
                case .injection(let injection):
                    handleLoosePlugin(.injection, payload: (try? SessionUpgradePlanner.pluginPayload(injection)) ?? SessionCore.JSONValue.null, time: time)
                case .retry(let retry):
                    handleLoosePlugin(.retry, payload: (try? SessionUpgradePlanner.pluginPayload(retry)) ?? SessionCore.JSONValue.null, time: time)
                case .rewrite(let rewrite):
                    handleLoosePlugin(.rewrite, payload: (try? SessionUpgradePlanner.pluginPayload(rewrite)) ?? SessionCore.JSONValue.null, time: time)
                case .sessionEnd:
                    // 关轮推迟到下一段开头(或链尾):下一段开头的错位条目要先落位进本轮(设计报告 3.9)。
                    turnEndLine = line
                }
            }
        }

        private static func isSegmentPreamble(_ line: JournalLine) -> Bool {
            switch line.entry {
            case .sessionStart, .continuation, .ledgerRestart, .ledgerResume: return true
            default: return false
            }
        }

        private func openTurn(at time: Int64) {
            turn += 1
            step = 0
            turnOpen = true
            turnEndLine = nil
            turnCallOwners = [:]
            emit(.turnStart(TurnStartData(turn: turn)), surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: nil)
        }

        // MARK: 条目

        private func handleItem(_ record: ItemRecord, lineIndex: Int, time: Int64, segmentID: String) throws {
            if let mark = record.mark, mark != .append {
                try handleReplaceItem(item: record.item, ledgerSeq: record.ledgerSeq, mark: mark,
                                      time: time, segmentID: segmentID, lineIndex: lineIndex)
                return
            }
            switch record.item {
            case .user(let text):
                try handleUserItem(record: record, text: text, time: time, segmentID: segmentID, lineIndex: lineIndex)
            case .observation(let observation):
                openStepIfNeeded(at: time)
                if record.ledgerSeq == group.survivorObservationSeq {
                    // 幸存观察(设计报告 3.5):user/message,来源 runtime-context。
                    appendToBuffer(UpgradePlannedEvent(
                        data: .userMessage(UserMessage(
                            id: SessionUpgradePlanner.legacyMessageID(segmentID, ledgerSeq: record.ledgerSeq, lineIndex: lineIndex),
                            content: [ContentBlock.text(TextBlock(text: observation.text))],
                            source: .unknown(kind: "runtime-context",
                                             fields: .object(["kind": .string("runtime-context")])))),
                        surfaceOp: .append, time: time, ledgerSeq: record.ledgerSeq), time: time)
                } else {
                    var payload: [String: SessionCore.JSONValue] = [
                        "text": .string(observation.text),
                        "capturedAt": .number(observation.capturedAt),
                    ]
                    if let ms = record.ms { payload["ms"] = .number(Double(ms)) }
                    if let image = record.image { payload["image"] = .string(image) }
                    appendLoose(SessionUpgradePlanner.pluginEvent(.observation, .object(payload), time: time), time: time)
                }
            case .assistant(let message):
                try handleAssistantItem(record: record, message: message, time: time, segmentID: segmentID, lineIndex: lineIndex)
            case .toolResult(let callID, let name, let result):
                handleToolResultItem(record: record, callID: callID, name: name, result: result,
                                     time: time, segmentID: segmentID, lineIndex: lineIndex)
            }
        }

        private func handleUserItem(record: ItemRecord, text: String, time: Int64, segmentID: String, lineIndex: Int) throws {
            // 轮界歧义(设计报告 3.9):插队读在「没有工具调用的回复之后」——steer 槽算同一轮,
            // follow-up 槽算新的一轮。提前关掉的一轮按 completed 收尾(数据里没有这种段,防御性处理)。
            if let open = buffer, open.hasAssistant {
                let slot = record.inboxId.flatMap { notesByID[$0]?.slot }
                if slot == .followUp || (slot == nil && record.inboxId == nil) {
                    flushStep()
                    try closeOpenTurn(syntheticReason: .completed)
                    openTurn(at: time)
                    warnings.append("段中按 follow-up 旁注切开新轮:\(segmentID) 行 \(lineIndex)")
                }
            }
            openStepIfNeeded(at: time)
            appendToBuffer(UpgradePlannedEvent(
                data: .userMessage(UserMessage(
                    id: record.inboxId ?? SessionUpgradePlanner.legacyMessageID(segmentID, ledgerSeq: record.ledgerSeq, lineIndex: lineIndex),
                    content: [ContentBlock.text(TextBlock(text: text))],
                    source: SessionUpgradePlanner.userSource(record: record, text: text))),
                surfaceOp: .append, time: time, ledgerSeq: record.ledgerSeq), time: time)
        }

        private func handleAssistantItem(record: ItemRecord, message: AgentCore.AssistantMessage, time: Int64,
                                         segmentID: String, lineIndex: Int) throws {
            openStepIfNeeded(at: time)
            let turnStep = (turn: buffer?.turn ?? turn, step: buffer?.step ?? step)
            if let seq = record.ledgerSeq {
                turnStepOfEntry[seq] = turnStep
                modelOfEntry[seq] = record.model ?? ""
            }
            var content: [ContentBlock] = []
            if !message.text.isEmpty { content.append(.text(TextBlock(text: message.text))) }
            var callPlans: [UpgradePlannedEvent] = []
            for call in message.calls {
                // 参数序列化(设计报告第 6 节默认 7):JSONValue 紧凑输出(键字典序,确定性),内容无损;
                // 核对按 JSON 值相等,不按字符串比(白名单,ADR-0033 第 6 节)。
                let arguments = call.arguments.encoded()
                content.append(.toolCall(ToolCallBlock(id: call.id, name: call.name, arguments: arguments)))
                callPlans.append(UpgradePlannedEvent(
                    data: .toolCall(ToolCallData(turn: turnStep.turn, step: turnStep.step,
                                                 callId: call.id, name: call.name, arguments: arguments)),
                    time: time, ledgerSeq: nil))
                turnCallOwners[call.id] = turnStep
            }
            if let stamp = record.requestStamp, let runtimeContext = stamp.runtimeContext, !runtimeContext.isEmpty {
                // 请求尾部原文挂在对应 assistant/message 前(设计报告 3.8)。
                appendToBuffer(SessionUpgradePlanner.pluginEvent(.requestTail, .object(["runtimeContext": .string(runtimeContext)]), time: time),
                               time: time)
            }
            appendToBuffer(UpgradePlannedEvent(
                data: .assistantMessage(AssistantMessageData(
                    turn: turnStep.turn, step: turnStep.step,
                    message: SessionCore.AssistantMessage(
                        id: SessionUpgradePlanner.legacyMessageID(segmentID, ledgerSeq: record.ledgerSeq, lineIndex: lineIndex),
                        content: content,
                        source: ModelMessageSource(provider: "vela", model: record.model ?? "")),
                    stream: [],
                    usage: record.usage.map(SessionUpgradePlanner.usage),
                    interrupted: record.interrupted ? true : nil)),
                surfaceOp: .append, time: time, ledgerSeq: record.ledgerSeq), time: time)
            for plan in callPlans { appendToBuffer(plan, time: time) }
            buffer?.hasAssistant = true
        }

        private func handleToolResultItem(record: ItemRecord, callID: String, name: String, result: ToolResult,
                                          time: Int64, segmentID: String, lineIndex: Int) {
            let turnStep = turnCallOwners[callID] ?? currentTurnStep()
            if let seq = record.ledgerSeq { turnStepOfEntry[seq] = turnStep }
            let plan = makeToolResultPlan(record: record, callID: callID, name: name, result: result,
                                          turnStep: turnStep, time: time, segmentID: segmentID, lineIndex: lineIndex)
            if buffer != nil {
                // 结果紧跟回复,属于打开着的这一步(缓冲未关时也照常进,保持行序)。
                appendToBuffer(plan, time: time)
            } else {
                // 错位的结果(防御):不开步,直接落位在步界之间。
                emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                     time: time, ledgerSeq: plan.ledgerSeq)
            }
        }

        private func makeToolResultPlan(record: ItemRecord?, callID: String, name: String, result: ToolResult,
                                        turnStep: (turn: Int, step: Int), time: Int64,
                                        segmentID: String, lineIndex: Int,
                                        forcedMeta: SessionCore.JSONValue? = nil,
                                        forcedID: String? = nil) -> UpgradePlannedEvent {
            var meta: SessionCore.JSONValue?
            if let forcedMeta {
                if case .object(let fields) = forcedMeta, fields.isEmpty {
                    meta = nil
                } else {
                    meta = forcedMeta
                }
            } else if let record {
                var fields: [String: SessionCore.JSONValue] = [:]
                if let effect = result.effect, let encoded = try? SessionUpgradePlanner.pluginPayload(effect) {
                    fields["effect"] = encoded
                }
                if let image = record.image { fields["image"] = .string(image) }
                if let ms = record.ms { fields["ms"] = .number(Double(ms)) }
                meta = fields.isEmpty ? nil : .object(fields)
            }
            let ledgerSeq = record?.ledgerSeq
            if let ledgerSeq, let meta { metaOfEntry[ledgerSeq] = meta }
            let messageID = forcedID ?? SessionUpgradePlanner.legacyMessageID(segmentID, ledgerSeq: ledgerSeq, lineIndex: lineIndex)
            if let ledgerSeq { messageIDOfEntry[ledgerSeq] = messageID }
            return UpgradePlannedEvent(
                data: .toolResult(ToolResultData(
                    turn: turnStep.turn, step: turnStep.step,
                    message: ToolResultMessage(
                        id: messageID,
                        content: [ContentBlock.text(TextBlock(text: result.detail))],
                        source: ToolMessageSource(callId: callID),
                        toolCallId: callID,
                        isError: result.ok ? nil : true),
                    meta: meta)),
                surfaceOp: .append, time: time, ledgerSeq: ledgerSeq)
        }

        // MARK: 替换条目(压缩检查点 / 瘦身短版 / 修复替换)

        private func handleReplaceItem(item: ConversationItem, ledgerSeq: Int?, mark: ModelViewMark,
                                       time: Int64, segmentID: String, lineIndex: Int) throws {
            if compactionContext != nil {
                // 压缩检查点:start 与 summary 已直接落位,这里直接落位(设计报告 3.6)。
                flushStepContent()
                let (plan, anomaly) = try makeReplacement(item: item, ledgerSeq: ledgerSeq, mark: mark,
                                                          time: time, segmentID: segmentID, lineIndex: lineIndex,
                                                          inCompaction: true)
                if let anomaly { emitLoose(anomaly, time: time) }
                emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                     time: time, ledgerSeq: plan.ledgerSeq)
                return
            }
            if buffer != nil, buffer?.hasAssistant != true {
                // 瘦身短版落在步内(请求配置之后、回复之前):进缓冲保持行序。
                let (plan, anomaly) = try makeReplacement(item: item, ledgerSeq: ledgerSeq, mark: mark,
                                                          time: time, segmentID: segmentID, lineIndex: lineIndex,
                                                          inCompaction: false)
                if let anomaly { appendToBuffer(anomaly, time: time) }
                appendToBuffer(plan, time: time)
                return
            }
            // 步界之间的瘦身短版(步开在上一步的收尾之后):关上一步,直接落位。
            flushStep()
            let (plan, anomaly) = try makeReplacement(item: item, ledgerSeq: ledgerSeq, mark: mark,
                                                      time: time, segmentID: segmentID, lineIndex: lineIndex,
                                                      inCompaction: false)
            if let anomaly { emitLoose(anomaly, time: time) }
            emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                 time: time, ledgerSeq: plan.ledgerSeq)
        }

        /// 替换条目 → 事件。返回 (事件, 降级说明插件);降级时事件照普通 append 追加、原条目不动
        /// (设计报告 3.6 表 #1、#4)。被盖清单与锚点的校验照旧折叠的规矩。
        private func makeReplacement(item: ConversationItem, ledgerSeq: Int?, mark: ModelViewMark,
                                     time: Int64, segmentID: String, lineIndex: Int,
                                     inCompaction: Bool) throws -> (UpgradePlannedEvent, UpgradePlannedEvent?) {
            guard case .replace(let first, let last, let anchor, let summarySeq) = mark else {
                throw SessionUpgradePlanner.ConversionError.unexpectedReplacement
            }
            var degradeReason: String?
            var coveredSeqs: [Int]?
            if let summarySeq {
                if let pending = pendingSummaries[summarySeq], summarySeq < (ledgerSeq ?? Int.max),
                   pending.covered.first == first, pending.covered.last == last {
                    coveredSeqs = pending.covered
                } else if let pending = pendingSummaries[summarySeq] {
                    degradeReason = "留底清单(\(pending.covered.first ?? 0)-\(pending.covered.last ?? 0))与标记(\(first)-\(last))首尾对不上"
                } else {
                    degradeReason = "盖多条却找不到它的留底记录"
                }
            } else if first == last {
                coveredSeqs = [first]
            } else {
                degradeReason = "盖多条却没有留底序号"
            }
            if let seq = ledgerSeq, !(anchor >= 1 && anchor <= seq) {
                degradeReason = "锚点 \(anchor) 越界"
                coveredSeqs = nil
            }
            let shadowed = (coveredSeqs ?? []).compactMap { surfaceSeqOfEntry[$0] }.filter { surfaceNodes.contains($0) }
            let contiguous = SessionUpgradePlanner.contiguousRun(shadowed, in: surfaceNodes)
            if degradeReason == nil && shadowed.isEmpty {
                degradeReason = "被盖条目都已不在模型视图里"
            }
            var anomaly: UpgradePlannedEvent?
            if let reason = degradeReason ?? (contiguous ? nil : "被盖清单在模型视图里不连续") {
                anomaly = SessionUpgradePlanner.pluginEvent(.compactionAnomaly,
                    .object(["detail": .string("替换条目 #\(ledgerSeq.map(String.init) ?? "?") 降级为普通追加:\(reason)")]),
                    time: time)
                warnings.append("压缩映射降级:\(segmentID) #\(ledgerSeq.map(String.init) ?? "?"):\(reason)")
            }
            var surfaceOp: SurfaceOp?
            var sourceEventSeqs: [SessionSeq]?
            if anomaly == nil, let firstShadowed = shadowed.first, let lastShadowed = shadowed.last {
                surfaceOp = .replace(startSeq: try SessionSeq(firstShadowed), endSeq: try SessionSeq(lastShadowed))
                var sources = try shadowed.map { try SessionSeq($0) }
                if inCompaction, let context = compactionContext {
                    // 逐字照 region.ts:512-515:[compaction/start, compaction/summary, …shadowed]。
                    sources.insert(try SessionSeq(context.startEventSeq), at: 0)
                    if let summarySeq, let summaryEvent = pendingSummaries[summarySeq]?.eventSeq {
                        sources.insert(try SessionSeq(summaryEvent), at: 1)
                    }
                }
                var seen = Set<Int>()
                sourceEventSeqs = sources.filter { seen.insert($0.value).inserted }
            } else {
                surfaceOp = .append
            }
            let plan = try replacementEvent(item: item, ledgerSeq: ledgerSeq, time: time, segmentID: segmentID,
                                            lineIndex: lineIndex, surfaceOp: surfaceOp,
                                            sourceEventSeqs: sourceEventSeqs, covered: coveredSeqs ?? [])
            return (plan, anomaly)
        }

        private func replacementEvent(item: ConversationItem, ledgerSeq: Int?, time: Int64, segmentID: String,
                                      lineIndex: Int, surfaceOp: SurfaceOp?, sourceEventSeqs: [SessionSeq]?,
                                      covered: [Int]) throws -> UpgradePlannedEvent {
            let messageID = SessionUpgradePlanner.legacyMessageID(segmentID, ledgerSeq: ledgerSeq, lineIndex: lineIndex)
            // assistant/message 的替换:要盖住被遮节点就得带 sourceEventSeqs,而 assistant/message 禁带
            // (它嵌自己的流)——结构上表达不了,当场给一句人话,整场按转换失败留着(设计报告 3.9
            // 的作废替换走到这里)。
            if case .assistant = item, case .replace = surfaceOp {
                throw SessionUpgradePlanner.ConversionError.assistantReplacement(ledgerSeq: ledgerSeq)
            }
            switch item {
            case .user(let text):
                // 检查点正文(压缩的摘要)或作废说明(修复替换),模型看它就是一条 user 消息。
                return UpgradePlannedEvent(
                    data: .userMessage(UserMessage(id: messageID,
                                                   content: [ContentBlock.text(TextBlock(text: text))],
                                                   source: .user)),
                    surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs, time: time, ledgerSeq: ledgerSeq)
            case .assistant(let message):
                let turnStep = covered.first.flatMap { turnStepOfEntry[$0] } ?? currentTurnStep()
                if let ledgerSeq { turnStepOfEntry[ledgerSeq] = turnStep }
                let model = covered.first.flatMap { modelOfEntry[$0] } ?? group.vela.model ?? ""
                var content: [ContentBlock] = []
                if !message.text.isEmpty { content.append(.text(TextBlock(text: message.text))) }
                for call in message.calls {
                    content.append(.toolCall(ToolCallBlock(id: call.id, name: call.name, arguments: call.arguments.encoded())))
                }
                return UpgradePlannedEvent(
                    data: .assistantMessage(AssistantMessageData(
                        turn: turnStep.turn, step: turnStep.step,
                        message: SessionCore.AssistantMessage(id: messageID, content: content,
                                                  source: ModelMessageSource(provider: "vela", model: model)),
                        stream: [])),
                    surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs, time: time, ledgerSeq: ledgerSeq)
            case .toolResult(let callID, let name, let result):
                // 瘦身短版只许改内容(surface.ts:463-492):turn/step 与 meta 都取被盖节点的,
                // 否则追加期校验(assertToolResultRewrite)会拒。
                let turnStep = covered.first.flatMap { turnStepOfEntry[$0] } ?? currentTurnStep()
                if let ledgerSeq { turnStepOfEntry[ledgerSeq] = turnStep }
                let meta = covered.first.flatMap { metaOfEntry[$0] }
                // 消息 id 取被盖节点的:assertToolResultRewrite 把双方 content 清空后整体比较,id 在比较范围内。
                let coveredID = covered.first.flatMap { messageIDOfEntry[$0] } ?? messageID
                let synthetic = ItemRecord(item: .toolResult(callID: callID, name: name, result: result))
                var plan = makeToolResultPlan(record: synthetic, callID: callID, name: name, result: result,
                                              turnStep: turnStep, time: time, segmentID: segmentID, lineIndex: lineIndex,
                                              forcedMeta: meta, forcedID: coveredID)
                plan.surfaceOp = surfaceOp
                plan.sourceEventSeqs = sourceEventSeqs
                return plan
            case .observation:
                throw SessionUpgradePlanner.ConversionError.unexpectedReplacement
            }
        }

        // MARK: 账记录(压缩四条与请求配置)

        private func handleLedgerRecord(_ entry: LedgerEntry, index: Int, lines: [JournalLine],
                                        time: Int64, segmentID: String, manualCompaction: Bool) throws {
            switch entry.kind {
            case .compactionStart:
                flushStep()
                let id = "legacy:\(segmentID):\(entry.seq)"
                let turnValue = manualCompaction ? nil : (turnOpen ? turn : nil)
                let eventSeq = emit(.compactionStart(CompactionStartData(compactionId: id, turn: turnValue)),
                                    surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: entry.seq)
                compactionContext = (compactionId: id, turn: turnValue, startEventSeq: eventSeq)
            case .compactionSummary(let summary):
                flushStep()
                let id = compactionContext?.compactionId ?? "legacy:\(segmentID):\(entry.seq)"
                let shadowed = summary.covered.compactMap { surfaceSeqOfEntry[$0] }.filter { surfaceNodes.contains($0) }
                let start = shadowed.first ?? 0
                let end = shadowed.last ?? 0
                let checkpointText = SessionUpgradePlanner.lookaheadCheckpointText(lines: lines, from: index)
                let summaryBlocks: [ContentBlock] = checkpointText.map { [ContentBlock.text(TextBlock(text: $0))] } ?? []
                var rawOutput: [ContentBlock]?
                var llmStreamCall: Bool?
                if let draft = summary.draft {
                    rawOutput = [ContentBlock.text(TextBlock(text: draft))]
                    llmStreamCall = true
                }
                let eventSeq = emit(.compactionSummary(CompactionSummaryData(
                    compactionId: id,
                    summary: summaryBlocks,
                    shadowedRange: ShadowedRange(start: try SessionSeq(start), end: try SessionSeq(end)),
                    shadowedSeqs: try shadowed.map { try SessionSeq($0) },
                    shadowedTokenCount: summary.tokensBefore ?? 0,
                    provider: "vela",
                    model: summary.model ?? "",
                    rawOutput: rawOutput,
                    llmStreamCall: llmStreamCall)),
                    surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: entry.seq)
                pendingSummaries[entry.seq] = (covered: summary.covered, eventSeq: eventSeq)
            case .compactionEnd(let end):
                flushStep()
                let id = compactionContext?.compactionId ?? "legacy:\(segmentID):\(entry.seq)"
                emit(.compactionEnd(CompactionEndData(compactionId: id, turn: compactionContext?.turn, error: end.failure)),
                     surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: entry.seq)
                compactionContext = nil
            case .request(let config):
                try handleRequest(config, ledgerSeq: entry.seq, time: time, segmentID: segmentID)
            case .item:
                break
            }
        }

        private func handleRequest(_ config: RequestConfig, ledgerSeq: Int, time: Int64, segmentID: String) throws {
            openStepIfNeeded(at: time)
            // system(设计报告 3.8):第一条 append 占节点 0;与节点 0 不同才 replace 节点 0。
            if currentSystem != config.system {
                let message = SystemMessage(
                    id: "legacy:\(segmentID):\(ledgerSeq)",
                    content: config.system.isEmpty ? [] : [ContentBlock.text(TextBlock(text: config.system))],
                    source: SystemPromptMessageSource())
                let openTurn = buffer?.turn ?? turn
                let openStep = buffer?.step ?? step
                let stepOpenTime = buffer?.openTime ?? time
                if currentSystem == nil {
                    buffer?.systemPlan = UpgradePlannedEvent(
                        data: .systemMessage(SystemMessageData(turn: openTurn, step: openStep, message: message)),
                        surfaceOp: .append, time: stepOpenTime, ledgerSeq: ledgerSeq)
                } else if let node0 = systemEventSeq {
                    buffer?.systemPlan = UpgradePlannedEvent(
                        data: .systemMessage(SystemMessageData(turn: openTurn, step: openStep, message: message)),
                        surfaceOp: .replace(startSeq: try SessionSeq(node0), endSeq: try SessionSeq(node0)),
                        sourceEventSeqs: [try SessionSeq(node0)],
                        time: stepOpenTime, ledgerSeq: ledgerSeq)
                }
                currentSystem = config.system
            }
            // tools + model → request/header(设计报告 3.8):空工具表省略(requestHeader 校验拒空表)。
            let schemas = config.tools.map(SessionUpgradePlanner.toolSchema)
            let header = EpochHeader(config: LlmCallConfig(provider: "vela", model: config.model ?? ""),
                                     tools: schemas.isEmpty ? nil : schemas)
            let canonical = canonicalHeader(header)
            let reason: RequestHeaderReason
            if headerCount == 0 {
                reason = .initial
            } else if !segmentHasRequest {
                // 每个后续段的第一次请求 → resume(对应 DSH「循环实例对已有头的第一笔请求」)。
                reason = .resume
            } else if let last = lastCanonicalHeader, headerEquals(last, canonical) {
                reason = .series
            } else {
                reason = .change
            }
            buffer?.plans.append(UpgradePlannedEvent(
                data: .requestHeader(RequestHeaderData(header: header, reason: reason)),
                time: time, ledgerSeq: ledgerSeq))
            headerCount += 1
            lastCanonicalHeader = canonical
            segmentHasRequest = true
            if !contextWritten {
                // request/context 只在首条 header 后写一次(设计报告 3.8;路由不变不重写)。
                buffer?.plans.append(UpgradePlannedEvent(
                    data: .requestContext(RequestContext(provider: "vela", model: config.model ?? "")),
                    time: time, ledgerSeq: nil))
                contextWritten = true
            }
            if config.memoryCatalog != nil || config.steadyTail != nil {
                var payload: [String: SessionCore.JSONValue] = [:]
                if let catalog = config.memoryCatalog { payload["memoryCatalog"] = .string(catalog) }
                if let tail = config.steadyTail { payload["steadyTail"] = .string(tail) }
                buffer?.plans.append(SessionUpgradePlanner.pluginEvent(.requestTail, .object(payload), time: time))
            }
        }

        // MARK: 门控 / 收件口 / 防御性行型

        private func handleGate(_ decision: GateDecision, time: Int64) {
            var payload: [String: SessionCore.JSONValue] = [
                "callID": .string(decision.callID),
                "tool": .string(decision.tool),
                "reason": .string(decision.reason),
                "outcome": .string(decision.outcome.rawValue),
            ]
            if let ruleID = decision.ruleID { payload["ruleID"] = .string(ruleID) }
            if let waitMs = decision.waitMs { payload["waitMs"] = .number(Double(waitMs)) }
            if let always = decision.always { payload["always"] = .bool(always) }
            appendLoose(SessionUpgradePlanner.pluginEvent(.gate, .object(payload), time: time), time: time)
        }

        private func handleNote(_ note: JournalEntry.InboxNote, time: Int64) {
            notesByID[note.id] = note
            // 读走的旁注不记 splice(设计报告 3.7):持久痕迹就是那条 id 相同的 user/message。
            guard !group.readInputIDs.contains(note.id) else { return }
            emitSplice(note: note, time: time)
        }

        private func emitSplice(note: JournalEntry.InboxNote, time: Int64) {
            let message = UserMessage(id: note.id,
                                      content: [ContentBlock.text(TextBlock(text: note.text))],
                                      source: SessionUpgradePlanner.noteSource(note.source, id: note.id))
            appendLoose(UpgradePlannedEvent(
                data: .agentInboxSpliced(InboxSplice(target: SessionUpgradePlanner.inboxTarget,
                                                     start: nextTurnCount, inserted: [message])),
                time: time, ledgerSeq: nil), time: time)
            nextTurnCount += 1
        }

        private func handleDiscard(_ discard: JournalEntry.InboxDiscard, time: Int64) {
            guard let note = notesByID[discard.id] else {
                warnings.append("作废的旁注找不到原文,跳过:\(discard.id)")
                return
            }
            let message = UserMessage(id: note.id,
                                      content: [ContentBlock.text(TextBlock(text: note.text))],
                                      source: SessionUpgradePlanner.noteSource(note.source, id: note.id))
            // 作废(设计报告 3.7):补一对 splice——先 insert(next-turn 队尾)再 remove(同位置,canceled);
            // 不补 insert 就无可删,投影终态与「曾收下又作废」的痕迹都丢。
            appendLoose(UpgradePlannedEvent(
                data: .agentInboxSpliced(InboxSplice(target: SessionUpgradePlanner.inboxTarget,
                                                     start: nextTurnCount, inserted: [message])),
                time: time, ledgerSeq: nil), time: time)
            appendLoose(UpgradePlannedEvent(
                data: .agentInboxSpliced(InboxSplice(target: SessionUpgradePlanner.inboxTarget,
                                                     start: nextTurnCount, removedCount: 1,
                                                     inserted: [], outcome: .canceled)),
                time: time, ledgerSeq: nil), time: time)
        }

        /// 收件口 splice 与散件插件(utterance 等):步开着进缓冲保持行序,步界之间直接落位。
        private func appendLoose(_ plan: UpgradePlannedEvent, time: Int64) {
            if buffer != nil {
                appendToBuffer(plan, time: time)
            } else {
                emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                     time: time, ledgerSeq: plan.ledgerSeq)
            }
        }

        private func handleLoosePlugin(_ type: VelaUpgradePluginType, payload: SessionCore.JSONValue, time: Int64) {
            appendLoose(SessionUpgradePlanner.pluginEvent(type, payload, time: time), time: time)
        }

        // MARK: 轮与步的开合

        private func openStepIfNeeded(at time: Int64) {
            if let open = buffer, open.hasAssistant { flushStep() }
            if buffer == nil {
                step += 1
                buffer = StepBuffer(turn: turn, step: step, openTime: time, lastTime: time)
            } else if var open = buffer {
                open.lastTime = max(open.lastTime, time)
                buffer = open
            }
        }

        /// 落位步内容(step/start → system → 按行序其余),step/end 留给关步或关轮补。
        private func flushStepContent() {
            guard let closing = buffer else { return }
            buffer = nil
            emit(.stepStart(StepStartData(turn: closing.turn, step: closing.step)),
                 surfaceOp: nil, sourceEventSeqs: nil, time: closing.openTime, ledgerSeq: nil)
            if let system = closing.systemPlan {
                let seq = emit(system.data, surfaceOp: system.surfaceOp, sourceEventSeqs: system.sourceEventSeqs,
                               time: system.time, ledgerSeq: system.ledgerSeq)
                // 节点 0 的落位序号在落位时才知道;system 变了要 replace 它(systemEventSeq)。
                systemEventSeq = seq
            }
            for plan in closing.plans {
                emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                     time: plan.time, ledgerSeq: plan.ledgerSeq)
            }
            pendingStepEnd = (turn: closing.turn, step: closing.step, time: closing.lastTime)
        }

        private func emitStepEnd() {
            guard let ending = pendingStepEnd else { return }
            pendingStepEnd = nil
            emit(.stepEnd(StepEndData(turn: ending.turn, step: ending.step)),
                 surfaceOp: nil, sourceEventSeqs: nil, time: ending.time, ledgerSeq: nil)
        }

        private func flushStep() {
            flushStepContent()
            emitStepEnd()
        }

        /// 关轮。会话收尾行在三处落位:gate-rules 插件、task-run-end 插件、turn/end(设计报告 3.1)。
        /// 崩溃留下的开放轮用 SessionCore 的 interruptedTurnClosers 补齐;grantedRules 为空不落插件。
        private func closeOpenTurn(syntheticReason: SessionCore.TurnEndReason? = nil) throws {
            guard turnOpen else { return }
            flushStepContent()
            // rebuild 补的收尾条目属于本轮收尾:先落位(设计报告 3.9),再补关步与关轮。
            try emitPendingFillers()
            if turnEndLine == nil && syntheticReason == nil {
                // 崩溃留下的开放轮:补收尾事件(时间戳沿用最后一个真实事件),step/end 由它一起补。
                let closers = interruptedTurnClosers(try wiredEvents())
                for closer in closers {
                    emit(closer.data, surfaceOp: closer.surfaceOp, sourceEventSeqs: closer.sourceEventSeqs,
                         time: closer.time, ledgerSeq: nil)
                }
                pendingStepEnd = nil
            } else {
                emitStepEnd()
                if let endLine = turnEndLine, case .sessionEnd(let end) = endLine.entry {
                    let time = UpgradeGroup.epochMilliseconds(endLine.timestamp)
                    if !end.grantedRules.isEmpty {
                        emitPlugin(.gateRules, .object(["grantedRules": .array(end.grantedRules.map { .string($0) })]), time: time)
                    }
                    if group.kind == .taskRun, let taskRun = end.taskRun,
                       let payload = try? SessionUpgradePlanner.pluginPayload(taskRun) {
                        emitPlugin(.taskRunEnd, payload, time: time)
                    }
                    emit(.turnEnd(TurnEndData(turn: turn, reason: SessionUpgradePlanner.turnEndReason(end))),
                         surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: nil)
                } else if let synthetic = syntheticReason {
                    emit(.turnEnd(TurnEndData(turn: turn, reason: synthetic)),
                         surfaceOp: nil, sourceEventSeqs: nil, time: events.last?.time ?? 0, ledgerSeq: nil)
                }
            }
            turnOpen = false
            turnEndLine = nil
        }

        // MARK: 错位条目与补的收尾条目

        /// 下一段开头、第一条 user 之前错位记下的条目(rebuild 补的收尾结果在下一次运行开头补记):
        /// 属于上一轮,落进打开着的步缓冲(在 step/end 之前),没有缓冲就步界之间直接落位。
        private func emitCarryOver(lines: [JournalLine], indices: [Int], segmentID: String) throws {
            for index in indices {
                let line = lines[index]
                guard case .item(let record) = line.entry else { continue }
                let known = max(events.last?.time ?? 0, buffer?.lastTime ?? 0)
                let time = known > 0 ? known : UpgradeGroup.epochMilliseconds(line.timestamp)
                if let mark = record.mark, mark != .append {
                    let (plan, anomaly) = try makeReplacement(item: record.item, ledgerSeq: record.ledgerSeq,
                                                              mark: mark, time: time, segmentID: segmentID,
                                                              lineIndex: index, inCompaction: false)
                    appendOrEmit(plan, anomaly: anomaly, time: time)
                } else if case .toolResult(let callID, let name, let result) = record.item {
                    let turnStep = turnCallOwners[callID] ?? currentTurnStep()
                    if let seq = record.ledgerSeq { turnStepOfEntry[seq] = turnStep }
                    let plan = makeToolResultPlan(record: record, callID: callID, name: name, result: result,
                                                  turnStep: turnStep, time: time, segmentID: segmentID, lineIndex: index)
                    appendOrEmit(plan, anomaly: nil, time: time)
                }
            }
        }

        /// rebuild 补的收尾条目(不在任何段的会话记录里):作为上一轮收尾的 tool/result 落位(设计报告 3.9)。
        private func emitPendingFillers() throws {
            let fillers = pendingFillers
            pendingFillers = []
            for entry in fillers {
                guard case .item(let item, let mark) = entry.kind else { continue }
                let time = events.last?.time ?? 0
                if mark == .append {
                    guard case .toolResult(let callID, let name, let result) = item else { continue }
                    let turnStep = turnCallOwners[callID] ?? currentTurnStep()
                    turnStepOfEntry[entry.seq] = turnStep
                    var plan = makeToolResultPlan(record: nil, callID: callID, name: name, result: result,
                                                  turnStep: turnStep, time: time, segmentID: group.sessionID,
                                                  lineIndex: entry.seq, forcedID: "legacy:\(group.sessionID):\(entry.seq)")
                    plan.ledgerSeq = entry.seq
                    appendOrEmit(plan, anomaly: nil, time: time)
                } else {
                    let made = try makeReplacement(item: item, ledgerSeq: entry.seq, mark: mark,
                                                   time: time, segmentID: group.sessionID,
                                                   lineIndex: entry.seq, inCompaction: false)
                    appendOrEmit(made.0, anomaly: made.1, time: time)
                }
            }
        }

        private func appendOrEmit(_ plan: UpgradePlannedEvent, anomaly: UpgradePlannedEvent?, time: Int64) {
            if buffer != nil {
                if let anomaly { appendToBuffer(anomaly, time: time) }
                appendToBuffer(plan, time: time)
            } else {
                if let anomaly { emitLoose(anomaly, time: time) }
                emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                     time: time, ledgerSeq: plan.ledgerSeq)
            }
        }

        // MARK: 落位原语

        @discardableResult
        private func emit(_ data: SessionEventData, surfaceOp: SurfaceOp?, sourceEventSeqs: [SessionSeq]?,
                          time: Int64, ledgerSeq: Int?) -> Int {
            let seq = events.count
            events.append(UpgradePlannedEvent(data: data, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs,
                                              time: time, ledgerSeq: ledgerSeq))
            if let op = surfaceOp, SessionEventData.isSurfaceEligibleType(data.type) {
                switch op {
                case .append:
                    surfaceNodes.append(seq)
                    if let ledgerSeq { surfaceSeqOfEntry[ledgerSeq] = seq }
                case .replace(let start, let end):
                    if let startIndex = surfaceNodes.firstIndex(of: start.value),
                       let endIndex = surfaceNodes.firstIndex(of: end.value), startIndex <= endIndex {
                        surfaceNodes.replaceSubrange(startIndex...endIndex, with: [seq])
                    } else {
                        warnings.append("替换区间定位不到(surface \(start)..\(end)),surface 节点表不再对齐")
                    }
                    if let ledgerSeq { surfaceSeqOfEntry[ledgerSeq] = seq }
                }
            }
            return seq
        }

        private func emitLoose(_ plan: UpgradePlannedEvent, time: Int64) {
            emit(plan.data, surfaceOp: plan.surfaceOp, sourceEventSeqs: plan.sourceEventSeqs,
                 time: time, ledgerSeq: plan.ledgerSeq)
        }

        private func emitPlugin(_ type: VelaUpgradePluginType, _ payload: SessionCore.JSONValue, time: Int64) {
            let plan = SessionUpgradePlanner.pluginEvent(type, payload, time: time)
            emit(plan.data, surfaceOp: nil, sourceEventSeqs: nil, time: time, ledgerSeq: nil)
        }

        private func appendToBuffer(_ plan: UpgradePlannedEvent, time: Int64) {
            guard var open = buffer else { return }
            open.plans.append(plan)
            open.lastTime = max(open.lastTime, time)
            buffer = open
        }

        private func currentTurnStep() -> (turn: Int, step: Int) {
            (turn: max(turn, 1), step: max(step, 1))
        }

        private func wiredEvents() throws -> [SessionEvent] {
            var result: [SessionEvent] = []
            for (index, plan) in events.enumerated() {
                // 线上形状拼不出来是规划期的内部错误,当场抛、整场按转换失败处理,不静默丢。
                result.append(try UpgradeWire.event(from: plan, seq: index))
            }
            return result
        }
    }

    /// 步缓冲:一步的行先攒着,关步时按 DSH 顺序落位(设计报告 3.0)。
    struct StepBuffer {
        let turn: Int
        let step: Int
        let openTime: Int64
        var lastTime: Int64
        /// 本步 request 行带来的 system(按 DSH 顺序提到 user 消息之前)
        var systemPlan: UpgradePlannedEvent?
        /// 其余计划,按行序
        var plans: [UpgradePlannedEvent] = []
        var hasAssistant = false
    }
}

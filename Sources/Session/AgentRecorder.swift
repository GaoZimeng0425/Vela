import Foundation
import AgentCore
import Transcriber

/// 一场 Agent 会话的记录端(ADR-0020):写入端 + 循环事件之间的计时。
/// 每场新建、作为参数一路传下去——不挂在 AgentFlow 实例上,记录不会串到别的会话。
/// 没有会话记录时(tape = nil)各方法都是空操作。
@MainActor
final class AgentRecorder {
    private let tape: SessionTape?
    private let model: String?
    private let started: ContinuousClock.Instant
    private var stepStarted: ContinuousClock.Instant?
    private var requestStarted: ContinuousClock.Instant?
    private var firstText: ContinuousClock.Instant?
    private var toolStarted: ContinuousClock.Instant?
    /// 本次工具调用里等用户放行的时长(从执行耗时里扣掉,避免与 gate 行的 waitMs 重复)
    private var approvalWaitMs = 0

    init(tape: SessionTape?, model: String?, started: ContinuousClock.Instant) {
        self.tape = tape
        self.model = model
        self.started = started
    }

    var sessionID: String? { tape?.id }

    func record(_ entry: JournalEntry, audio: RecordedAudio? = nil) async {
        await tape?.record(entry, audio: audio)
    }

    func gate(_ decision: GateDecision) async {
        approvalWaitMs += decision.waitMs ?? 0
        await tape?.record(.gate(decision))
    }

    /// 输入进了收件口:记一条旁注(ADR-0024 4.4 第 9 条)。
    func note(_ message: InboxMessage, slot: InboxSlot) async {
        await tape?.record(.inboxNote(.init(id: message.id, slot: slot, text: message.text)))
    }

    /// 输入被读走、入账成 user 条目:记条目并带上事件 id(与旁注对上)。
    func read(_ message: InboxMessage) async {
        await tape?.record(.item(ItemRecord(item: .user(message.text), inboxId: message.id)))
    }

    func end(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String? = nil, rules: Set<String> = []) async {
        await tape?.record(.sessionEnd(.init(
            outcome: outcome, reason: reason, grantedRules: rules.sorted(), totalMs: started.duration(to: .now).milliseconds)))
    }

    /// 循环事件 → 计时;日志追加 → 记录行(按条目种类取耗时)。
    func observe(_ event: LoopEvent) async {
        let now = ContinuousClock.now
        switch event {
        case .thinking:
            stepStarted = now
        case .textDelta:
            if firstText == nil { firstText = now }
        case .executing:
            toolStarted = now
            approvalWaitMs = 0
        case .toolFinished:
            break
        case .appended(let item):
            await tape?.record(.item(timed(item, at: now)))
        case .inputRead(let message):
            await read(message)
        }
    }

    /// 观察 = 「思考」到观察入账;回复 = 观察入账到回复入账(另记首字);工具结果 = 执行(扣掉等放行)。
    private func timed(_ item: ConversationItem, at now: ContinuousClock.Instant) -> ItemRecord {
        switch item {
        case .observation:
            defer { requestStarted = now; firstText = nil }
            return ItemRecord(item: item, ms: stepStarted.map { $0.duration(to: now).milliseconds })
        case .assistant:
            var firstTextMs: Int?
            if let requestStarted, let firstText { firstTextMs = requestStarted.duration(to: firstText).milliseconds }
            return ItemRecord(item: item, model: model, ms: requestStarted.map { $0.duration(to: now).milliseconds },
                              firstTextMs: firstTextMs)
        case .toolResult:
            defer { toolStarted = nil }  // 未执行的(补配对)没有执行耗时
            return ItemRecord(item: item, ms: toolStarted.map { max(0, $0.duration(to: now).milliseconds - approvalWaitMs) })
        case .user:
            return ItemRecord(item: item)
        }
    }
}

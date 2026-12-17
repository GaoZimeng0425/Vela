import Foundation
import AgentCore
import Transcriber

/// 一场 Agent 会话的记录端(ADR-0020):写入端 + 循环事件之间的计时。
/// 每场新建、作为参数一路传下去——不挂在运行器实例上,记录不会串到别的会话。
/// 没有会话记录时(tape = nil)各方法都是空操作。
@MainActor
final class AgentRecorder {
    private var tape: SessionTape?
    /// 压缩换段换下来的旧段(数写失败用)
    private var earlierTapes: [SessionTape] = []
    /// 事先发好、换段时优先用的下一段号(见 `opening`)
    private var reservedSegment: SessionTape?
    /// 压缩时换新文件段用(ADR-0024 4.8 第 8 条);nil = 不分段(单测)
    private let journal: SessionJournal?
    /// 新文件段的开场行(与这次运行的开场同种类、同模型、同输入方式)
    private let segmentStart: JournalEntry.SessionStart?
    /// 收到压缩开始、还没看到下文:成功(下一条是留底)就换新段再落,失败(下一条是结束)就落在当前段
    private var pendingCompactionStart: LedgerEntry?
    private let model: String?
    private let started: ContinuousClock.Instant
    private var stepStarted: ContinuousClock.Instant?
    private var requestStarted: ContinuousClock.Instant?
    private var firstText: ContinuousClock.Instant?
    /// 每个调用各记各的开始时刻:一步可以同时跑几个调用(ADR-0026 第 7 节),播报会交错
    private var toolStarted: [String: ContinuousClock.Instant] = [:]
    /// 每个调用各记各的等放行时长(从执行耗时里扣掉,避免与 gate 行的 waitMs 重复)
    private var approvalWaitMs: [String: Int] = [:]
    /// 写入队尾:每一行都排在上一行之后落盘。入队是同步的:调用方在主线程同一段同步代码里先放进格、
    /// 紧接着排旁注(中间没有挂起点),循环读走它的事件要回到主线程才入队,所以旁注一定先于那条条目落盘
    private var lastWrite: Task<Void, Never>?

    init(tape: SessionTape?, model: String?, started: ContinuousClock.Instant,
         journal: SessionJournal? = nil, segmentStart: JournalEntry.SessionStart? = nil) {
        self.tape = tape
        self.journal = journal
        self.segmentStart = segmentStart
        self.model = model
        self.started = started
    }

    /// 当场开一场主 Agent 的记录:发号、排开场行,之后排的行(旁注等)都接在它后面。不等落盘,所以可以在
    /// 收下输入的同一段同步代码里开好并接着记旁注;没有会话记录时是空操作的记录端。
    /// `reserved`:事先发好的号(当前段、压缩换段用的下一段),手动压缩在占位那一刻发,文件序才排在之后来的输入之前;
    /// 没用上的号不写行,就不产生文件
    static func opening(_ start: JournalEntry.SessionStart, journal: SessionJournal?, model: String?,
                        reserved: ReservedTapes? = nil) -> AgentRecorder {
        let recorder = AgentRecorder(tape: reserved?.current ?? journal?.makeTape(), model: model, started: .now, journal: journal,
                                     segmentStart: start)
        recorder.reservedSegment = reserved?.next
        recorder.enqueue(.sessionStart(start))
        return recorder
    }

    var sessionID: String? { tape?.id }
    /// 这一场用过的各段 id(含压缩换下来的旧段),从旧到新
    var segmentIDs: [String] { (earlierTapes + [tape].compactMap { $0 }).map(\.id) }
    /// 本次运行已往文件写过接续行或账条目(写过就算这个文件接上了链)
    private(set) var hasWritten = false

    func record(_ entry: JournalEntry, audio: RecordedAudio? = nil) async {
        await enqueue(entry, audio: audio).value
    }

    /// 排进写入队尾,返回这一行的写入任务。顺手记下这一行在队列里的时刻:排队慢的行把它写进文件(见 `WriteTiming`)
    @discardableResult
    private func enqueue(_ entry: JournalEntry, audio: RecordedAudio? = nil) -> Task<Void, Never> {
        noteWritten(entry)
        let previous = lastWrite
        let tape = tape
        let queued = Date()
        let task = Task {
            let started = Date()
            await previous?.value
            let timing = WriteTiming(queued: queued, started: started, previousDone: previous == nil ? nil : Date())
            await tape?.record(entry, audio: audio, timing: timing)
        }
        lastWrite = task
        return task
    }

    func gate(_ decision: GateDecision) async {
        if let wait = decision.waitMs { approvalWaitMs[decision.callID, default: 0] += wait }
        await record(.gate(decision))
    }

    /// 模型请求的一次重试(ADR-0026 4.1):只记进会话记录,不进账
    func retry(_ retry: JournalEntry.Retry) async {
        await record(.retry(retry))
    }

    /// 输入进了收件口:同步排一条旁注(ADR-0024 4.4 第 9 条),返回它的写盘任务。调用方先放进格(放不进就不记,
    /// 免得留下孤立旁注)、再在同一段同步代码里调这里;要「旁注落盘之后才算收下」的(节点适配器回 hub 之前)等这个任务。
    @discardableResult
    func note(_ message: InboxMessage, slot: InboxSlot, source: ChatFeed.Source) -> Task<Void, Never> {
        enqueue(.inboxNote(.init(id: message.id, slot: slot, text: message.text, source: source)))
    }

    /// 手动停止作废的输入:按 id 各记一条(重启后算已处理,不标「未处理」)
    func discard(_ ids: [String]) {
        for id in ids { enqueue(.inboxDiscard(.init(id: id))) }
    }

    /// 等已排的行都落盘(测试与退出前用)
    func flush() async {
        await lastWrite?.value
    }

    /// 等已排的行都落盘,数这一场(含压缩换出来的各段)有几行没写进去;没有会话记录为 0
    func failedWrites() async -> Int {
        await flush()
        var count = 0
        for written in earlierTapes + [tape].compactMap({ $0 }) { count += await written.failedWrites }
        return count
    }

    /// 输入被读走、入账成 user 条目(账序号 `seq`):记条目并带上事件 id(与旁注对上)。
    func read(_ message: InboxMessage, seq: Int) async {
        await record(.item(ItemRecord(item: .user(message.text), inboxId: message.id, ledgerSeq: seq)))
    }

    /// 账上的一条原样落盘(带账序号;会话条目走 item 行,压缩记录与请求配置走各自的类型)。
    func record(ledger entry: LedgerEntry) async {
        await record(.ledger(entry))
    }

    private func noteWritten(_ entry: JournalEntry) {
        switch entry {
        case .continuation, .item, .ledgerRecord: hasWritten = hasWritten || tape != nil
        default: break
        }
    }

    /// 压缩记录落盘(ADR-0024 4.8 第 8 条):每次压缩成功从一个新文件段开始,新段开头是这次压缩的四条,
    /// 之后循环重记的请求配置也落在新段;保留的尾部留在原来的段里。摘要失败只有开始与结束两条,留在当前段,不换段。
    private func recordCompaction(_ entry: LedgerEntry) async {
        switch entry.kind {
        case .compactionStart:
            if let stale = pendingCompactionStart { await record(ledger: stale) }
            pendingCompactionStart = entry
            return
        case .compactionSummary:
            await startSegment()
        default:
            break
        }
        if let start = pendingCompactionStart {
            pendingCompactionStart = nil
            await record(ledger: start)
        }
        await record(ledger: entry)
    }

    /// 换新文件段:开场行 + 接上一段(continuation,标明同一次运行),之后排队的行都写进新段。没有会话记录时什么也不做。
    /// 写入队列不清空:换段前已排队的行照样落进旧段,换段后的接在它们之后(旁注不会因换段丢掉或排到前面去)。
    private func startSegment() async {
        guard let journal, let segmentStart, let previous = tape?.id else { return }
        let next: SessionTape
        if let reserved = reservedSegment {
            reservedSegment = nil
            await reserved.record(.sessionStart(segmentStart))
            next = reserved
        } else {
            next = await journal.open(segmentStart)
        }
        if let tape { earlierTapes.append(tape) }
        tape = next
        await record(.continuation(.init(from: previous, ledgerItems: 0, sameRun: true)))
    }

    func end(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String? = nil, rules: Set<String> = [],
             taskRun: JournalEntry.TaskRunEnd? = nil) async {
        await record(.sessionEnd(.init(
            outcome: outcome, reason: reason, grantedRules: rules.sorted(), totalMs: started.duration(to: .now).milliseconds,
            taskRun: taskRun)))
    }

    /// 挂到事件实例上(ADR-0028):会话记录关心的七种播报(执行完不记)。交回凭据,要摘的时候用。
    /// 谁先注册谁先收到——落盘要先于界面,所以组装时把它排在最前面
    @discardableResult
    func register(on events: LoopEvents, hook: String = "会话记录") -> [LoopEvents.Handle] {
        Self.listen(hook, on: events) { [weak self] in self }
    }

    /// 同上,只是每条播报到了再问「现在这一场的记录端是谁」(主 Agent 的事件实例长住,见 `Relay`)
    @MainActor
    private static func listen(_ hook: String, on events: LoopEvents,
                               _ recorder: @escaping @MainActor () -> AgentRecorder?) -> [LoopEvents.Handle] {
        [
            events.on(hook) { [recorder] (_: Thinking) in await recorder()?.thought() },
            events.on(hook) { [recorder] (_: TextDelta) in await recorder()?.firstCame() },
            events.on(hook) { [recorder] (event: Executing) in await recorder()?.toolBegan(event.call.id) },
            events.on(hook) { [recorder] (event: Appended) in await recorder()?.observe(event) },
            events.on(hook) { [recorder] (event: InputRead) in await recorder()?.observe(event) },
            events.on(hook) { [recorder] (event: CompactionAppended) in await recorder()?.observe(event) },
            events.on(hook) { [recorder] (event: RequestAppended) in await recorder()?.observe(event) },
        ]
    }

    private func thought() { stepStarted = ContinuousClock.now }
    private func firstCame() { if firstText == nil { firstText = ContinuousClock.now } }
    /// 按调用 id 各记各的:同时跑的几个调用互不覆盖,各自的耗时各自算
    private func toolBegan(_ callID: String) {
        toolStarted[callID] = ContinuousClock.now
        approvalWaitMs[callID] = 0
    }

    func observe(_ event: Appended) async {
        guard let item = event.entry.item else { return }
        var timedRecord = timed(item, at: .now)
        timedRecord.ledgerSeq = event.entry.seq
        timedRecord.requestStamp = event.entry.requestStamp
        timedRecord.hook = event.entry.hook
        // 用量与「被打断」标记随账上的那条一起落盘(ADR-0026 第 3 节、4.3)
        timedRecord.usage = event.entry.usage
        timedRecord.interrupted = event.entry.interrupted
        await record(.item(timedRecord))
    }

    func observe(_ event: InputRead) async {
        await read(event.message, seq: event.seq)
    }

    func observe(_ event: CompactionAppended) async {
        // 替换条目带着标记落 item 行(原样投影不收它),压缩记录各落一行;重启按账序号原样重建
        await recordCompaction(event.entry)
    }

    func observe(_ event: RequestAppended) async {
        await record(ledger: event.entry)
    }

    /// 主 Agent 的事件实例长住、记录端每场运行换一个(ADR-0028 第 1 节第 6 条):中转先注册、长住,
    /// 播报到了交给「现在这一场的记录端」。一场运行结束就断开,不串到下一场
    @MainActor
    final class Relay {
        private var handles: [LoopEvents.Handle] = []
        private var current: AgentRecorder?

        /// 最先注册:落盘要先于界面。只能调一次
        func register(on events: LoopEvents) {
            handles = AgentRecorder.listen("会话记录", on: events) { [weak self] in self?.current }
        }

        func begin(_ recorder: AgentRecorder) { current = recorder }
        func end() { current = nil }

        /// 现在这一场记录端的段 id
        var sessionID: String? { current?.sessionID }
        /// 现在这一场的记录端;两场之间没有
        var recorder: AgentRecorder? { current }
    }

    /// 观察 = 「思考」到观察入账;回复 = 观察入账到回复入账(另记首字);工具结果 = 各自的执行(扣掉各自的等放行)。
    /// 同时跑的几个调用各记各的(ADR-0026 第 7 节);顺序执行时与按一个变量记的数值逐字相同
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
        case .toolResult(let callID, _, _):
            defer {
                toolStarted[callID] = nil  // 未执行的(补配对)没有执行耗时
                approvalWaitMs[callID] = nil
            }
            return ItemRecord(item: item, ms: toolStarted[callID].map {
                max(0, $0.duration(to: now).milliseconds - (approvalWaitMs[callID] ?? 0))
            })
        case .user:
            return ItemRecord(item: item)
        }
    }
}

/// 事先发好的两个记录号:当前段与压缩换段用的下一段(见 `AgentRecorder.opening`)
struct ReservedTapes {
    let current: SessionTape
    let next: SessionTape

    init?(_ journal: SessionJournal?) {
        guard let journal else { return nil }
        current = journal.makeTape()
        next = journal.makeTape()
    }
}

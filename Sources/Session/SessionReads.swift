import AgentCore
import Foundation
import SessionCore

// 从会话事件读出来的几样(ADR-0033 第 11.6 节):切回列表要的对话摘要、翻记录查账、任务卡某一步的全文与整份任务的原料、
// 保留期清理。都只读:活着的会话直接读内存里的日志,其余的冷读文件。切换前这些各自解析会话记录的段与本,现在只有一种读法。

/// 一场对话的摘要(切回列表的一行)
public struct ResumableConversation: Sendable, Equatable, Identifiable {
    /// 这场对话的会话 id(切回时交回它)
    public let id: String
    /// 最后一次写入的时刻
    public let lastAt: Date
    /// 第一句用户原话(没有为 nil)
    public let firstSaid: String?
    /// 用户的话与回复正文一共几条
    public let messageCount: Int

    public init(id: String, lastAt: Date, firstSaid: String?, messageCount: Int) {
        self.id = id
        self.lastAt = lastAt
        self.firstSaid = firstSaid
        self.messageCount = messageCount
    }
}

/// 翻记录查账(ADR-0024 4.9 第 3 条)里字面上对得上的一条
public struct LedgerHit: Sendable, Equatable {
    /// 第几场对话:0 = 当前这场,1 = 最近搁下的那场,依次往前
    public let book: Int
    /// 那条事件的序号
    public let seq: Int
    /// 那条事件入账的时刻
    public let at: Date
    public let text: String

    public init(book: Int, seq: Int, at: Date, text: String) {
        self.book = book
        self.seq = seq
        self.at = at
        self.text = text
    }
}

/// 一次查账的结果
public struct LedgerSearchResult: Sendable, Equatable {
    /// 对得上的条目(按时间从旧到新,最多 `limit` 条)
    public let hits: [LedgerHit]
    /// 有对话在盘上却读不出(坏文件),结果可能不全
    public let incomplete: Bool

    public init(hits: [LedgerHit], incomplete: Bool) {
        self.hits = hits
        self.incomplete = incomplete
    }
}

/// 干活 Agent 一次运行的收尾(ADR-0024 4.2 第 2 条):写在这场任务会话的 `vela/task-run-end` 里。
/// 字段与线上形状同切换前的收尾行(转换器给旧数据写的也是这一份)
public struct TaskRunEnd: Sendable, Equatable, Codable {
    /// completed / failed(与结果事件的类型后缀一致)
    public let result: String
    /// 结论(完成时)
    public let conclusion: String?
    /// 失败原因(stepsExhausted / stuck / approvalDenied / error / stopped / truncated)
    public let failureReason: String?
    /// 失败的补充说明
    public let detail: String?
    /// 捎话读到几条
    public let noticesRead: Int
    /// 没来得及读的捎话原文(运行结束时还在插队格里的)
    public let unreadNotices: [String]
    /// 这次运行的用量合计(ADR-0026 第 3 节);没数据为 nil
    public let usage: AgentCore.TokenUsage?

    public init(result: String, conclusion: String? = nil, failureReason: String? = nil, detail: String? = nil,
                noticesRead: Int = 0, unreadNotices: [String] = [], usage: AgentCore.TokenUsage? = nil) {
        self.result = result
        self.conclusion = conclusion
        self.failureReason = failureReason
        self.detail = detail
        self.noticesRead = noticesRead
        self.unreadNotices = unreadNotices
        self.usage = usage
    }
}

/// 清理前对账要交给记忆的东西(ADR-0024 4.9 第 9 条「先补后删」):还在盘上的每份干活任务的会话,
/// 与这次要删的对话里的每个检查点。Session 不认识记忆,只把能补出档案与存档的原料交出去,补不补、怎么补由组装根定。
public struct ArchiveSources: Sendable, Equatable {
    /// 档案里的一步:工具名 + 一句话结果(与任务卡上的一步同一个写法)
    public struct Step: Sendable, Equatable {
        public let tool: String
        public let note: String

        public init(tool: String, note: String) {
            self.tool = tool
            self.note = note
        }
    }

    /// 一次任务的运行(一场会话)
    public struct TaskRun: Sendable, Equatable {
        /// 那场会话的 id
        public let journalID: String
        public let taskID: String
        /// 任务类型(= 会话头上的档案)
        public let kind: String
        /// 任务说明(首条任务说明去掉「〔任务 … · …〕」那一行);没有首条为 nil
        public let instruction: String?
        /// 执行了的步骤(按先后)
        public let steps: [Step]
        /// 开场的时刻(会话头的创建时刻)
        public let startedAt: Date
        /// 收尾记录的时刻;没有收尾为 nil
        public let endedAt: Date?
        /// 收尾记录的交付结果;nil = 没有收尾(进程中途退出的运行,档案的结果写「无(进程中断)」)
        public let end: TaskRunEnd?

        public init(journalID: String, taskID: String, kind: String, instruction: String?, steps: [Step], startedAt: Date,
                    endedAt: Date?, end: TaskRunEnd?) {
            self.journalID = journalID
            self.taskID = taskID
            self.kind = kind
            self.instruction = instruction
            self.steps = steps
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.end = end
        }
    }

    /// 还在盘上的任务会话(按开场先后)
    public var taskRuns: [TaskRun]
    /// 这次要删的对话里的检查点
    public var checkpoints: [CheckpointRecord]

    public init(taskRuns: [TaskRun], checkpoints: [CheckpointRecord]) {
        self.taskRuns = taskRuns
        self.checkpoints = checkpoints
    }
}

/// 收对账原料的入口,交给 `prune` 的 `ensureArchived`:调用方先给出「这个任务号还要不要原料」(记忆里已有写全档案的不要),
/// 再拿回原料
public typealias ArchiveCollector = (_ needsTask: (String) -> Bool) -> ArchiveSources

/// 一份会话文件在盘上的状况:翻记录按任务号据此分「已清」「读不出」与「读得出、但不是任务的会话」
public enum SegmentState: Sendable, Equatable {
    /// 文件不在(按保留期清掉、手删)
    case missing
    /// 文件在,却读不出一场会话(坏内容)
    case unreadable
    /// 读得出一场会话
    case readable
}

extension AgentSessions {
    // MARK: - 任务

    /// 某一步那条回复的用量(ADR-0026 第 3 节):用量记在模型回复上,找带着这个调用 id 的那条回复(只认原样追加的)。
    /// 读不出(旧任务、接口没回报)为 nil
    public func stepUsage(sessionID: String, callID: String) async -> AgentCore.TokenUsage? {
        guard let events = try? await events(of: sessionID) else { return nil }
        for event in events {
            guard case .assistantMessage(let data) = event.data, event.surfaceOp == .append,
                  data.message.content.contains(where: { if case .toolCall(let call) = $0 { return call.id == callID }; return false }) else { continue }
            return data.usage.map(SessionRequestAssembly.usage)
        }
        return nil
    }

    /// 这场会话是哪件任务的(看会话头,不打开);不在、不是任务的会话为 nil
    func taskID(ofSession id: String) async -> String? {
        if let live = store.get(id) { return live.header.vela?.taskRun?.taskID }
        return await listed().first { $0.header.id == id }?.header.vela?.taskRun?.taskID
    }

    public func segmentState(id: String) async -> SegmentState {
        guard Self.isWellFormedID(id), persistence != nil else { return .missing }
        guard let snapshot = await listed().first(where: { $0.header.id == id }) else { return .missing }
        return (try? await events(of: snapshot.header.id)) == nil ? .unreadable : .readable
    }

    /// 一次任务的会话 → 对账原料(翻记录按任务号给原文用):不在盘上、读不出、或不是任务的会话为 nil
    public func taskRun(sessionID: String) async -> ArchiveSources.TaskRun? {
        guard let (snapshot, events) = await stored(sessionID) else { return nil }
        return Self.taskRun(of: snapshot, events: events)
    }

    private func stored(_ id: String) async -> (SessionPersistenceSnapshot, [SessionEvent])? {
        guard Self.isWellFormedID(id), persistence != nil,
              let snapshot = await listed().first(where: { $0.header.id == id }),
              let events = try? await events(of: id) else { return nil }
        return (snapshot, events)
    }

    /// 一场任务会话 → 对账原料。步骤取 `task-steps` 投影折出来的那些执行过的调用(补配对的「未执行」「已取消」没有开工,不算一步)
    static func taskRun(of snapshot: SessionPersistenceSnapshot, events: [SessionEvent]) -> ArchiveSources.TaskRun? {
        guard let info = snapshot.header.vela?.taskRun else { return nil }
        let projection = TaskStepsProjection()
        var state = TaskStepsState()
        var instruction: String?
        var ending: (at: Date, end: TaskRunEnd?)?
        for event in events {
            state = (try? projection.apply(state, event: event)) ?? state
            switch event.data {
            case .userMessage(let message):
                // 收尾之后又有输入 = 接着做了一轮:上一轮的收尾不算这一轮的
                ending = nil
                if instruction == nil,
                   case .user = message.source { instruction = WorkerAgentRunner.instruction(fromOpening: SessionRequestAssembly.text(of: message.content)) }
            case .plugin(let record) where record.type == VelaRecordType.taskRunEnd.rawValue:
                let data = Data(record.data.encoded().utf8)
                if let payload = try? JSONDecoder().decode(TaskRunEnd.self, from: data) {
                    ending = (Date(timeIntervalSince1970: Double(event.time) / 1000), payload)
                } else {
                    // 收尾记录在、载荷却解不开:记一笔,档案那边按「没有收尾」处理
                    DebugLog.write("会话 \(snapshot.header.id) 的收尾记录解不开:\(String(decoding: data, as: UTF8.self).prefix(200))")
                }
            default:
                break
            }
        }
        let steps = projection.view(state).filter { !$0.tool.isEmpty }.map { ArchiveSources.Step(tool: $0.tool, note: $0.note) }
        return ArchiveSources.TaskRun(journalID: snapshot.header.id, taskID: info.taskID, kind: info.profile, instruction: instruction,
                                      steps: steps, startedAt: Date(timeIntervalSince1970: Double(snapshot.header.createdAt) / 1000),
                                      endedAt: ending?.at, end: ending?.end)
    }

    // MARK: - 翻记录查账

    /// 字面上对得上的条目:用户的话与进过收件口的事件(任务结果、Webhook、定时)、挂钩追加的话、回复正文、
    /// 「工具名:结果」,时间在 `range` 内,跳过 `skippingTools` 这些工具的结果(翻记录自己的结果,免得越翻越多)。
    /// 全部有内容的对话都查:当前这场是第 0 本,往前搁下的依次排;每本从旧到新(只记了一句话的录音、开了没说上话的那场
    /// 不算一场对话,不查也不占号)。取最新的 `limit` 条。有对话读不出时 `incomplete`。`isCancelled` 每读一场之前看一次,
    /// 为真就停、交回已找到的
    public func search(_ query: String, in range: DateInterval, skippingTools: Set<String> = [], limit: Int = 10,
                       isCancelled: @escaping @Sendable () -> Bool = { false }) async -> LedgerSearchResult {
        let dialogues = await stored(kind: Self.dialogueKind)
        guard !query.isEmpty else { return LedgerSearchResult(hits: [], incomplete: false) }
        var hits: [LedgerHit] = []
        var incomplete = false
        var book = 0
        for snapshot in dialogues {
            if isCancelled() { break }
            guard let events = try? await events(of: snapshot.header.id) else {
                incomplete = true
                continue
            }
            guard Self.chatView(folding: events)?.rows.isEmpty == false || Self.hasUnreadInbox(events) else { continue }
            hits += Self.hits(in: events, book: book, matching: query, range: range, skippingTools: skippingTools)
            book += 1
        }
        // 几场对话在时间上可能交错(切回旧对话又接着聊):按时刻排了再取最新的几条
        let ordered = hits.sorted { ($0.at, $0.book, $0.seq) < ($1.at, $1.book, $1.seq) }
        return LedgerSearchResult(hits: Array(ordered.suffix(limit)), incomplete: incomplete)
    }

    /// 一场对话里字面对得上的条目(按事件先后)。工具结果写成「工具名:结果」,工具名取发出这次调用的那条回复
    static func hits(in events: [SessionEvent], book: Int, matching query: String, range: DateInterval,
                     skippingTools: Set<String>) -> [LedgerHit] {
        var names: [String: String] = [:]
        var hits: [LedgerHit] = []
        for event in events {
            if case .assistantMessage(let data) = event.data { noteToolNames(in: data.message.content, into: &names) }
            let at = Date(timeIntervalSince1970: Double(event.time) / 1000)
            guard range.contains(at), let text = searchableText(of: event, names: names, skippingTools: skippingTools),
                  text.localizedCaseInsensitiveContains(query) else { continue }
            hits.append(LedgerHit(book: book, seq: event.seq.value, at: at, text: text))
        }
        return hits
    }

    /// 一场会话里可搜的条目(全文检索索引用,ADR-0053):逐条给「用户的话 / 回复正文 / 工具名:结果」,
    /// 带账序号与时刻(与 `search` 同一套取料,只取不比);`skippingTools` 这些工具的结果不算(翻记录自己的结果,
    /// 免得越翻越多)。读不出一场为 nil。大文件逐条取料,不整读成一段。
    /// 每条先过 `redacted(_:)` 再出:活着的会话 `events(of:)` 回的是内存原文(抹除只在落盘那一处),
    /// 盘上的料已抹过、这里是恒等——内存原文因此不会跟着取料出去
    public func searchableEntries(of sessionID: String, skippingTools: Set<String> = []) async -> [(seq: Int, at: Date, text: String)]? {
        guard Self.isWellFormedID(sessionID), persistence != nil,
              let snapshot = await listed().first(where: { $0.header.id == sessionID }),
              let events = try? await events(of: snapshot.header.id) else { return nil }
        var names: [String: String] = [:]
        var entries: [(seq: Int, at: Date, text: String)] = []
        for event in events {
            if case .assistantMessage(let data) = event.data { Self.noteToolNames(in: data.message.content, into: &names) }
            guard let text = Self.searchableText(of: event, names: names, skippingTools: skippingTools) else { continue }
            entries.append((event.seq.value, Date(timeIntervalSince1970: Double(event.time) / 1000), redacted(text)))
        }
        return entries
    }

    /// 一条消息事件的文字:用户的话与进过收件口的事件、挂钩追加的话、回复正文、「工具名:结果」;观察(带 runtime-context
    /// 来源的)、替换进来的条目(压缩的检查点)与 `skipping` 里的工具结果不算
    static func searchableText(of event: SessionEvent, names: [String: String], skippingTools: Set<String>) -> String? {
        switch event.data {
        case .userMessage(let message):
            guard event.surfaceOp == .append, PluginRosterNote.text(of: message) == nil else { return nil }
            if case .runtimeContext = message.source { return nil }
            return SessionRequestAssembly.text(of: message.content)
        case .assistantMessage(let data):
            guard event.surfaceOp == .append else { return nil }
            return SessionRequestAssembly.reply(from: data.message.content).text
        case .toolResult(let data):
            // 瘦身短版是替换进来的同一条结果,不算第二条
            guard event.surfaceOp == .append else { return nil }
            let name = names[data.message.toolCallId] ?? ""
            return skippingTools.contains(name) ? nil : "\(name):\(SessionRequestAssembly.text(of: data.message.content))"
        default:
            return nil
        }
    }

    private static func noteToolNames(in blocks: [ContentBlock], into names: inout [String: String]) {
        for block in blocks {
            if case .toolCall(let call) = block { names[call.id] = call.name }
        }
    }

    /// 一场对话里的检查点(每处压缩成功、`compaction/summary` 后面紧跟的那条替换进来的 `user/message`)
    static func checkpoints(in events: [SessionEvent], of sessionID: String) -> [CheckpointRecord] {
        var records: [CheckpointRecord] = []
        var index = 0
        while index + 1 < events.count {
            guard case .compactionSummary = events[index].data,
                  case .userMessage(let message) = events[index + 1].data,
                  events[index + 1].surfaceOp != nil, events[index + 1].surfaceOp != .append else {
                index += 1
                continue
            }
            records.append(CheckpointRecord(journalID: sessionID, ledgerSeq: events[index + 1].seq.value,
                                            text: SessionRequestAssembly.text(of: message.content),
                                            recordedAt: Date(timeIntervalSince1970: Double(events[index + 1].time) / 1000)))
            index += 2
        }
        return records
    }

    // MARK: - 保留期清理

    /// 记录目录不进 Time Machine 备份:保留期(录音 7 天;记录 30 天)管不到备份里的副本
    public func excludeFromBackup() {
        guard let directory else { return }
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        _ = try? url.setResourceValues(values)
    }

    /// 保留期清理(ADR-0024 4.9 第 9 条「先补后删」):会话按文件的修改时间留 `days` 天,其中的原始录音只留 `audioDays` 天。
    /// 最新一场对话、活着(正在写)的会话与 `protecting` 点名的(当前切回的那场)不删。要删的先交给记忆对一遍
    /// (`ensureArchived`),补不进的留着。转换器的归档目录与暂存目录、投影缓存目录不按龄清理;旧格式的记录文件
    /// 归转换器管(挪进归档目录),这里不碰——没转过去的那些连它们的附件目录一起留着
    public func prune(keepingDays days: Int = AgentSessions.retentionDays, audioKeepingDays audioDays: Int = AgentSessions.audioRetentionDays,
                      protecting protectedIDs: Set<String> = [], ensureArchived: (@Sendable (ArchiveCollector) -> Set<String>)? = nil) async {
        guard let directory, persistence != nil else { return }
        let fileManager = FileManager.default
        let now = Date()
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        // 读不出原料的留着等下次;超过两倍保留期还读不出,放弃(记一笔)
        let giveUp = now.addingTimeInterval(-Double(days) * 2 * 86_400)
        let audioCutoff = now.addingTimeInterval(-Double(audioDays) * 86_400)
        let stored = await listed()
        func id(_ snapshot: SessionPersistenceSnapshot) -> String { snapshot.header.id }
        func modified(_ url: URL) -> Date? { (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        func isDirectory(_ url: URL) -> Bool {
            (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
        }
        // 归档目录与暂存目录的名字取自转换器那一处(ADR-0033 第 6 节);投影缓存的目录名在 SessionCore 里没有公开常量,
        // 这里只能照它的写法再写一遍
        let keptDirectories: Set<String> = [SessionUpgrade.archiveDirName, UpgradePaths.stagingDirectoryName, "session_projcache"]
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }

        var kept = protectedIDs.union(store.list().map(\.id))
        let dialogues = stored.filter { $0.header.vela?.kind == Self.dialogueKind }
        if let latest = dialogues.max(by: { Self.lastActivity($0) < Self.lastActivity($1) }) { kept.insert(id(latest)) }
        // 根下首行是会话头、却列不出一场会话的文件(头坏了):读不出原料的会话,与下面「读不出事件」的同样处理
        var unreadable: Set<String> = []
        let broken: [String] = names.compactMap { name in
            let fileID = String(name.dropLast(".jsonl".count))
            guard name.hasSuffix(".jsonl"), Self.isWellFormedID(fileID), !stored.contains(where: { id($0) == fileID }),
                  SessionUpgradeGrouping.looksLikeEventLogFile(directory.appendingPathComponent(name)) else { return nil }
            return fileID
        }
        let deleting = stored.filter { !kept.contains(id($0)) && Self.lastActivity($0) < cutoff }
        if let ensureArchived, !deleting.isEmpty {
            // 要删的任务会话都整份读出来(都要删了,不必再按任务号挑着读)
            var sources = ArchiveSources(taskRuns: [], checkpoints: [])
            for snapshot in deleting {
                guard let events = try? await events(of: id(snapshot)) else {
                    unreadable.insert(id(snapshot))
                    continue
                }
                switch snapshot.header.vela?.kind {
                case Self.taskKind:
                    if let run = Self.taskRun(of: snapshot, events: events) { sources.taskRuns.append(run) }
                case Self.dialogueKind:
                    sources.checkpoints += Self.checkpoints(in: events, of: id(snapshot))
                default:
                    break
                }
            }
            kept.formUnion(ensureArchived { _ in sources })
        }
        for snapshot in deleting where unreadable.contains(id(snapshot)) {
            if Self.lastActivity(snapshot) < giveUp {
                DebugLog.write("会话 \(id(snapshot)) 读不出、没法对账,已超过 \(days * 2) 天,放弃对账照删")
            } else {
                kept.insert(id(snapshot))
            }
        }
        func remove(_ url: URL) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                DebugLog.write("会话清理失败 \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        // 真删的:过了保留期、又没被对账留下的那几场(保留期内的只是不删,不在任何名单里)
        let doomed = Set(deleting.map(id)).subtracting(kept)
        let expiring = Set(broken.filter { modified(directory.appendingPathComponent("\($0).jsonl")).map { $0 < cutoff } == true })
        for name in names {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            if name.hasSuffix(".jsonl") {
                let fileID = String(name.dropLast(".jsonl".count))
                if stored.contains(where: { id($0) == fileID }) {
                    if doomed.contains(fileID) {
                        remove(url)
                        remove(URL(fileURLWithPath: "\(directory.path)/\(fileID).jsonl.lock")) // 写所有权的锁文件跟着走
                        remove(directory.appendingPathComponent("session_projcache/sessions/\(fileID).json", isDirectory: false))
                    }
                } else if expiring.contains(fileID), modified(url).map({ $0 < giveUp }) == true {
                    // 头坏了的会话文件:过了两倍保留期照删(没有原料可对账)
                    DebugLog.write("会话文件 \(fileID) 读不出一场会话,已超过 \(days * 2) 天,照删")
                    remove(url)
                    remove(URL(fileURLWithPath: "\(directory.path)/\(fileID).jsonl.lock")) // 写所有权的锁文件跟着走
                }
                continue
            }
            guard !keptDirectories.contains(name), isDirectory(url) else { continue }
            if stored.contains(where: { id($0) == name }) {
                // 附件目录(录音、外存的截图):会话删了跟着删;会话还在只清过期的录音。不跟随符号链接
                if doomed.contains(name) {
                    remove(url)
                } else if let files = try? fileManager.contentsOfDirectory(atPath: url.path) {
                    for file in files where file.hasPrefix("utterance-") && file.hasSuffix(".wav") {
                        let audio = url.appendingPathComponent(file, isDirectory: false)
                        if let date = modified(audio), date < audioCutoff { remove(audio) }
                    }
                }
            } else if Self.isWellFormedID(name), !fileManager.fileExists(atPath: directory.appendingPathComponent("\(name).jsonl").path),
                      modified(url).map({ $0 < cutoff }) == true {
                // 会话文件已经不在的附件目录(手删了文件):目录的修改时间过了保留期就清。
                // 文件还在、却不归这里管的(没转过去的旧格式记录)连目录一起不碰
                remove(url)
            }
        }
    }
}

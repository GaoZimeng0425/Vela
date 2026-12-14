import Foundation
import AgentCore

/// 清理前对账要交给记忆的东西(ADR-0024 4.9 第 9 条「先补后删」):还在盘上的每份干活 Agent 会话记录,
/// 与这次要删的主 Agent 旧段里的每个检查点。Session 不认识记忆,只把能补出档案与存档的原料交出去,补不补、怎么补由组装根定。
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

    /// 一份干活 Agent 的会话记录(一次运行一个文件,ADR-0024 4.2 第 1、2 条)
    public struct TaskRun: Sendable, Equatable {
        /// 会话记录 id(文件名)
        public let journalID: String
        public let taskID: String
        /// 任务类型(= 开场行上的 profile)
        public let kind: String
        /// 任务说明(首条任务说明去掉「〔任务 … · …〕」那一行);没有首条为 nil
        public let instruction: String?
        /// 执行了的步骤(按先后)
        public let steps: [Step]
        /// 开场行的时刻
        public let startedAt: Date
        /// 收尾行的时刻;没有收尾行为 nil
        public let endedAt: Date?
        /// 收尾行上交付的结果;nil = 没有收尾行(进程中途退出的运行,档案的结果写「无(进程中断)」)
        public let end: JournalEntry.TaskRunEnd?

        public init(journalID: String, taskID: String, kind: String, instruction: String?, steps: [Step], startedAt: Date,
                    endedAt: Date?, end: JournalEntry.TaskRunEnd?) {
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

    /// 还在盘上的干活 Agent 会话记录(按文件名,即开场先后)
    public let taskRuns: [TaskRun]
    /// 这次要删的主 Agent 旧段里的检查点(出处 = 所在段 + 账序号,时刻取那一行落盘的时刻)
    public let checkpoints: [CheckpointRecord]
    /// 这次要删、却读不出原料的记录 id:干活 Agent / 主 Agent 的记录读不出,或连开场行都读不出(分不出是谁的)。
    /// 没有原料就没法对账,`prune` 把它们留着(超过两倍保留期才放弃)
    public let unreadable: Set<String>

    public init(taskRuns: [TaskRun], checkpoints: [CheckpointRecord], unreadable: Set<String> = []) {
        self.taskRuns = taskRuns
        self.checkpoints = checkpoints
        self.unreadable = unreadable
    }
}

/// 收对账原料的入口,交给 `prune` 的 `ensureArchived`:调用方先给出「这个任务号还要不要原料」(记忆里已有写全档案的不要),
/// 再拿回原料。不要的干活 Agent 记录只读开场行,不整份读
public typealias ArchiveCollector = (_ needsTask: (String) -> Bool) -> ArchiveSources

extension SessionJournal {
    /// 收对账的原料(两段式):每个记录文件先只读开场行分类——干活 Agent 的(kind = task)按开场行上的任务号问 `needsTask`,
    /// 要的才整份读出一份 `TaskRun`;主 Agent 的、又在 `deleting` 里的,读出其中的检查点。
    /// 要删的文件读不出(开场行读不出,或干活 Agent / 主 Agent 的记录整份读不出)记进 `unreadable`:没有原料就没有可删的依据
    func archiveSources(names: [String], deleting: Set<String>, needsTask: (String) -> Bool = { _ in true }) -> ArchiveSources {
        var runs: [ArchiveSources.TaskRun] = []
        var checkpoints: [CheckpointRecord] = []
        var unreadable = Set<String>()
        for name in names.sorted() where name.hasSuffix(".jsonl") {
            let id = String(name.dropLast(".jsonl".count))
            let url = fileURL(for: id)
            guard case .sessionStart(let start)? = Self.firstLine(url)?.entry else {
                if deleting.contains(id) { unreadable.insert(id) }
                continue
            }
            switch start.kind {
            case .task:
                if let taskID = start.taskRun?.taskID, !needsTask(taskID) { continue }
                guard let lines = try? Self.readLines(url), let run = Self.taskRun(id, lines) else {
                    if deleting.contains(id) { unreadable.insert(id) }
                    continue
                }
                runs.append(run)
            case .agent where deleting.contains(id):
                guard let lines = try? Self.readLines(url) else {
                    unreadable.insert(id)
                    continue
                }
                checkpoints += Self.checkpoints(id, lines)
            default:
                continue
            }
        }
        return ArchiveSources(taskRuns: runs, checkpoints: checkpoints, unreadable: unreadable)
    }

    /// 一份会话记录文件在盘上的状况:翻记录按任务号据此分「已清」「读不出」与「读得出、但不是干活 Agent 的记录」
    public enum SegmentState: Sendable, Equatable {
        /// 文件不在(按保留期清掉、手删)
        case missing
        /// 文件在,却解析不出一场会话(空文件、坏内容)
        case unreadable
        /// 读得出一场会话
        case readable
    }

    /// 外来的 id(写法不对,如 `../../x`)不读盘,当作不在
    public func segmentState(id: String) -> SegmentState {
        guard Self.isWellFormedID(id) else { return .missing }
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let lines = try? Self.readLines(url), Self.parse(lines, id: id) != nil else { return .unreadable }
        return .readable
    }

    /// 一份干活 Agent 的会话记录(翻记录按任务号给原文用):还在盘上、读得出就交回,已清或不是干活 Agent 的为 nil
    /// 外来的 id(写法不对)不读盘,为 nil
    public func taskRun(journalID: String) -> ArchiveSources.TaskRun? {
        guard Self.isWellFormedID(journalID), let lines = try? Self.readLines(fileURL(for: journalID)) else { return nil }
        return Self.taskRun(journalID, lines)
    }

    /// 文件的第一行(开场行很短,只读开头一块,不把整份读进来;容错解码,同 `readLines`)
    static func firstLine(_ url: URL) -> JournalLine? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 * 1024),
              let line = head.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first else { return nil }
        return try? JSONDecoder().decode(JournalLine.self, from: Data(String(decoding: line, as: UTF8.self).utf8))
    }

    /// 一份干活 Agent 的会话记录 → 对账原料。步骤 = 执行过的工具结果(带执行耗时的;补配对的「未执行」「已取消」没有耗时,
    /// 不算一步,与任务卡一致),一句话写法同任务卡
    static func taskRun(_ id: String, _ lines: [JournalLine]) -> ArchiveSources.TaskRun? {
        guard let first = lines.first, case .sessionStart(let start) = first.entry, let info = start.taskRun else { return nil }
        var instruction: String?
        var steps: [ArchiveSources.Step] = []
        var ending: (at: Date, end: JournalEntry.TaskRunEnd?)?
        for line in lines {
            switch line.entry {
            case .item(let record) where record.mark == nil:
                switch record.item {
                case .user(let text) where instruction == nil:
                    instruction = WorkerAgentRunner.instruction(fromOpening: text)
                case .toolResult(_, let name, let result) where record.ms != nil:
                    steps.append(.init(tool: name, note: WorkerAgentRunner.oneLine(result)))
                default:
                    break
                }
            case .sessionEnd(let end):
                ending = (line.timestamp, end.taskRun)
            default:
                break
            }
        }
        return ArchiveSources.TaskRun(journalID: id, taskID: info.taskID, kind: info.profile, instruction: instruction, steps: steps,
                                      startedAt: first.timestamp, endedAt: ending?.at, end: ending?.end)
    }

    /// 一段主 Agent 记录里的检查点:带留底引用的 user 替换条目(瘦身短版不带留底引用,不算)
    static func checkpoints(_ id: String, _ lines: [JournalLine]) -> [CheckpointRecord] {
        lines.compactMap { line in
            guard case .item(let record) = line.entry, case .replace(_, _, _, let summary)? = record.mark, summary != nil,
                  case .user(let text) = record.item, let seq = record.ledgerSeq else { return nil }
            return CheckpointRecord(journalID: id, ledgerSeq: seq, text: text, recordedAt: line.timestamp)
        }
    }
}

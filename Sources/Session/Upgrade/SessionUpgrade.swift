import AgentCore
import Foundation
import SessionCore

// 旧会话记录 → 新事件日志的一次性转换器(ADR-0033 第 6 节,地基第 4 步乙)。
// 设计规格:调研报告「旧会话记录 → 新事件日志一次性转换器:可实施设计」(2026-12-18)。
// 流程:分组(每本账一场、每个任务文件一场)→ 逐行规划事件 → SessionLog 种子构造(校验闸门,
// 任何一条不合规矩的事件当场抛错)→ 经 JSONLSessionPersistence 写进暂存目录 → 读回核对
// (模型历史逐条比对等)→ 提交(按计划清单挪旧、新文件落根)。转出来的文件与以后新写的文件
// 走同一条写入路径。
// 本转换器用一次,下一版删除;除测试外没有调用方,接入在切换步(ADR-0033 第 8 节第 8 条)。

typealias VelaUpgradePluginType = VelaRecordType

/// 一场会话的转换结果与核对结论。
public struct SessionUpgradeReport: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public enum Kind: String, Sendable {
            /// 一本账(主 Agent 的接续链)转成的一场会话
            case book
            /// 一个任务文件转成的一场会话
            case taskRun
        }

        public enum Result: Sendable, Equatable {
            case passed
            case failed(String)
        }

        public let kind: Kind
        /// 账头段 id / 任务文件 id,也是转出的会话 id 与文件名
        public let sessionID: String
        /// 这场会话覆盖的旧段,旧→新
        public let segments: [String]
        /// 旧记录行数(全部段合计;解码成功的行)
        public let oldLines: Int
        /// 转出的事件数(含尾部自动补的 session/end-seed)
        public let newEvents: Int
        /// 核对结论,按项:contiguous / modelHistory / system / requests / pairs / inbox / readBack / structure
        public let checks: [String: Result]
        /// 说明与计数:坏行、白名单命中次数、降级与跳过的原因等
        public let notes: [String]

        public init(kind: Kind, sessionID: String, segments: [String], oldLines: Int, newEvents: Int,
                    checks: [String: Result], notes: [String]) {
            self.kind = kind
            self.sessionID = sessionID
            self.segments = segments
            self.oldLines = oldLines
            self.newEvents = newEvents
            self.checks = checks
            self.notes = notes
        }

        /// 任一项核对不过就是失败;失败的场会话原样留着(不 rename、不落最终文件)。
        public var passed: Bool { checks.values.allSatisfy { if case .passed = $0 { return true }; return false } }
    }

    /// 全部尝试过的场(含失败的)
    public let items: [Item]
    /// 核对不过的场(原样留着)
    public let failures: [Item]
    /// 整体级别的说明(不属于某一场的警告:孤儿文件、丢弃的旁注、坏行等)
    public let warnings: [String]
    /// 提交做到一半的那几场(挪旧文件、落位新文件的中途出错):清单与暂存件原样留着,下次启动的恢复例程接着做
    public let interrupted: [String]
    /// 开头的恢复例程自己失败了:残留还在,下次启动再试
    public let recoveryFailed: Bool

    public init(items: [Item], failures: [Item], warnings: [String], interrupted: [String] = [], recoveryFailed: Bool = false) {
        self.items = items
        self.failures = failures
        self.warnings = warnings
        self.interrupted = interrupted
        self.recoveryFailed = recoveryFailed
    }

    public var succeeded: Bool { failures.isEmpty }

    /// 这一轮转换收尾了:没有做到一半的提交,恢复例程也没失败。没收尾的下次启动要再跑(`run` 是幂等的),
    /// 「只转一次」的开关要等它收尾才落——落早了,残留在暂存目录里的那场永远完不成
    public var settled: Bool { interrupted.isEmpty && !recoveryFailed }
}

public enum SessionUpgrade {
    /// 旧段归档的子目录名。这个名字还要给用户过目,所以字面量只在这一个常量出现;提交与
    /// `SessionJournal.prune` 的保留名单都取它,故意不做成参数——换了个名字而清理不知道,
    /// 归档就会被按龄清掉(设计报告第 6 节拍板项 1)。
    public static let archiveDirName = "pre-0033"

    /// 干跑:只读旧文件;新日志写到 stagingRoot;journalRoot 不动一个字节。
    public static func dryRun(journalRoot: URL, stagingRoot: URL) async throws -> SessionUpgradeReport {
        try await process(journalRoot: journalRoot, stagingRoot: stagingRoot, archiveDirName: nil, commit: nil)
    }

    /// 正式:dryRun → 核对 → 提交。通过核对的一场:写提交计划清单,旧段改名挪进
    /// `<root>/<archiveDirName>/`,暂存文件落位成 `<root>/<id>.jsonl`;不过的原样留着。
    /// 先跑恢复例程(按清单走,见 `SessionUpgradeCommit`),幂等:再跑只处理剩下的旧文件。
    public static func run(journalRoot: URL) async throws -> SessionUpgradeReport {
        let archiveDirName = Self.archiveDirName
        let journalRoot = journalRoot.standardizedFileURL
        let stagingRoot = journalRoot.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        // 恢复例程:按提交计划清单走,不依赖重新分组(已归档的段不在根下,重新分组拼出来的链是截短的)。
        var warnings: [String] = []
        var recoveryFailed = false
        do {
            warnings = try SessionUpgradeCommit.recover(journalRoot: journalRoot, stagingRoot: stagingRoot,
                                                        archiveDirName: archiveDirName)
        } catch {
            recoveryFailed = true
            warnings.append("恢复例程失败:\(error)")
        }
        let report = try await process(journalRoot: journalRoot, stagingRoot: stagingRoot,
                                       archiveDirName: archiveDirName) { item, stagedURL in
            try SessionUpgradeCommit.commit(item: item, stagedFile: stagedURL, journalRoot: journalRoot,
                                            stagingRoot: stagingRoot, archiveDirName: archiveDirName)
        }
        // 暂存目录收拾干净:写暂存件的句柄留下的锁文件(`.jsonl.lock`)跟着暂存件走,暂存件落位之后它们没有用处;
        // 目录空了就删掉,不留常驻的隐藏目录
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: stagingRoot.path) {
            for name in names where name.hasSuffix("\(UpgradePaths.journalSuffix).lock") {
                try? fm.removeItem(at: stagingRoot.appendingPathComponent(name))
            }
            if (try? fm.contentsOfDirectory(atPath: stagingRoot.path).isEmpty) == true {
                try? fm.removeItem(at: stagingRoot)
            }
        }
        return SessionUpgradeReport(items: report.items, failures: report.failures,
                                    warnings: warnings + report.warnings, interrupted: report.interrupted,
                                    recoveryFailed: recoveryFailed || report.recoveryFailed)
    }

    // MARK: - 内部驱动

    /// 分组 → 逐场:规划 → 种子构造 → 写暂存 → 核对 →(可选)提交。
    /// 单场失败(规划抛错、种子构造拒绝、核对不过)只影响那一场,记进报告继续下一场。
    /// 在途的提交由恢复例程处理;走到这里的暂存目录里没有未处理的残留。
    static func process(journalRoot: URL, stagingRoot: URL,
                        archiveDirName: String?, commit: ((SessionUpgradeReport.Item, URL) throws -> Void)?) async throws -> SessionUpgradeReport {
        let journal = SessionJournal(directory: journalRoot)
        let grouping = SessionUpgradeGrouping.groups(journal: journal)
        var items: [SessionUpgradeReport.Item] = []
        var warnings = grouping.warnings
        var interrupted: [String] = []
        for group in grouping.groups {
            do {
                let planned = try SessionUpgradePlanner.plan(group: group)
                let log = try SessionUpgradeWriter.makeLog(header: planned.header, plans: planned.events)
                let stagedURL = try await SessionUpgradeWriter.stage(root: stagingRoot, log: log)
                let (checks, verifyNotes) = await SessionUpgradeVerifier.verify(group: group, header: planned.header,
                                                                                log: log, stagingRoot: stagingRoot)
                let item = SessionUpgradeReport.Item(
                    kind: group.kind, sessionID: group.sessionID, segments: group.segmentIDs,
                    oldLines: group.oldLines, newEvents: log.seq.value,
                    checks: checks, notes: group.extraNotes + planned.warnings + verifyNotes)
                if group.badLines > 0 {
                    warnings.append("有坏行,核对按丢行后的记录进行:\(group.sessionID)(坏 \(group.badLines) 行)")
                }
                if let commit {
                    if item.passed {
                        do {
                            try commit(item, stagedURL)
                        } catch {
                            // 提交做到一半:清单与暂存件原样留着,下次启动的恢复例程接着做。不并进「核对不过」——
                            // 那一类是原样留着、不再试;这一类要再试
                            interrupted.append(group.sessionID)
                            items.append(item)
                            warnings.append("提交做到一半,下次启动接着做:\(group.sessionID):\(error)")
                            continue
                        }
                    } else {
                        warnings.append("核对不过、原样留着:\(group.sessionID)")
                        // 核对不过的暂存件用不上了(清单只在提交时才写,恢复例程不看它):连它的锁文件一起清掉
                        try? FileManager.default.removeItem(at: stagedURL)
                        try? FileManager.default.removeItem(at: URL(fileURLWithPath: stagedURL.path + ".lock"))
                    }
                }
                items.append(item)
            } catch {
                // 规划或写入被拒:一场转换失败不影响其余的场,旧文件原样留着。
                items.append(SessionUpgradeReport.Item(
                    kind: group.kind, sessionID: group.sessionID, segments: group.segmentIDs,
                    oldLines: group.oldLines, newEvents: 0,
                    checks: ["conversion": .failed(String(describing: error))], notes: []))
                warnings.append("转换失败:\(group.sessionID):\(error)")
            }
        }
        let failures = items.filter { !$0.passed }
        return SessionUpgradeReport(items: items, failures: failures, warnings: warnings, interrupted: interrupted)
    }
}

/// 转换器内部的固定路径与文件后缀。
enum UpgradePaths {
    /// run() 的暂存子目录:藏在 journalRoot 下,运行时的 list() 只扫根下的 *.jsonl 看不见它;
    /// prune 对根下目录的按龄清理已明确跳过它(见 SessionJournal.prune 的保留名单)。
    static let stagingDirectoryName = ".upgrade-staging"
    /// 提交计划清单的后缀(暂存目录里 `<id>.plan` 配 `<id>.jsonl`)。
    static let planSuffix = ".plan"
    static let journalSuffix = ".jsonl"
}

import Foundation
import SessionCore

// 旧会话记录 → 新事件日志的一次性转换器(ADR-0033 第 6 节,地基第 4 步乙)。
// 设计规格:调研报告「旧会话记录 → 新事件日志一次性转换器:可实施设计」(2026-12-18)。
// 流程:分组(每本账一场、每个任务文件一场)→ 逐行规划事件 → SessionLog 种子构造(校验闸门,
// 任何一条不合规矩的事件当场抛错)→ 经 JSONLSessionPersistence 写进暂存目录 → 读回核对
// (模型历史逐条比对等)→ 提交(改名挪旧、新文件落根)。转出来的文件与以后新写的文件走同一条写入路径。
// 本转换器用一次,下一版删除;除测试外没有调用方,接入在切换步(ADR-0033 第 8 节第 8 条)。

/// Vela 自有插件记录的类型名清单(ADR-0033 5.3 与设计报告第 6 节第 9 条)。这些名字还没给用户过目,
/// 全部集中在这一个枚举里,改起来只动这里;`vela/` 前缀带命名空间,不撞已知事件类型
/// (`SessionEventData.knownEventTypes`,追加期校验会查)。
enum VelaUpgradePluginType: String, CaseIterable {
    /// 门控裁决(原样,ADR-0033 5.3 明确门控走 vela/)
    case gate = "vela/gate"
    /// 被折叠出模型视图的观察(设计报告 3.5:幸存那条转 user/message,其余进这里)
    case observation = "vela/observation"
    /// 请求尾部的原文(memoryCatalog / steadyTail / runtimeContext;设计报告 3.8)
    case requestTail = "vela/request-tail"
    /// 干活任务的交付结果与收尾(session-end.taskRun 全字段)
    case taskRunEnd = "vela/task-run-end"
    /// 结束时的放行记忆(session-end.grantedRules,重启恢复放行记忆要用)
    case gateRules = "vela/gate-rules"
    /// 听写终稿(数据 0,防御性)
    case utterance = "vela/utterance"
    /// 听写终稿怎么输进去的(数据 0,防御性)
    case injection = "vela/injection"
    /// 模型请求的一次重试(数据 0,防御性)
    case retry = "vela/retry"
    /// 改写快路径(产品代码里没有写入方,ADR-0033 4.3「不搬」;真出现才转,数据 0)
    case rewrite = "vela/rewrite"
    /// 重新开始的谱系(ledger-restart.archived 映射成旧账转出的会话 id)
    case ledgerRestart = "vela/ledger-restart"
    /// 切回旧对话的谱系(resumed 保留段 id 原样,archived 映射成会话 id)
    case ledgerResume = "vela/ledger-resume"
    /// 压缩映射降级的说明(不连续被盖清单、坏留底引用;设计报告 3.6 表 #1、#4)
    case compactionAnomaly = "vela/compaction-anomaly"
}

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
        /// 旧记录行数(全部段合计)
        public let oldLines: Int
        /// 转出的事件数(含尾部自动补的 session/end-seed)
        public let newEvents: Int
        /// 核对结论,按项:contiguous / modelHistory / system / requests / pairs / inbox / readBack / structure
        public let checks: [String: Result]
        /// 说明与计数:白名单命中次数、降级与跳过的原因等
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
    /// 整体级别的说明(不属于某一场的警告:孤儿文件、丢弃的旁注等)
    public let warnings: [String]

    public init(items: [Item], failures: [Item], warnings: [String]) {
        self.items = items
        self.failures = failures
        self.warnings = warnings
    }

    public var succeeded: Bool { failures.isEmpty }
}

public enum SessionUpgrade {
    /// 干跑:只读旧文件;新日志写到 stagingRoot;journalRoot 不动一个字节。
    public static func dryRun(journalRoot: URL, stagingRoot: URL) async throws -> SessionUpgradeReport {
        try await process(journalRoot: journalRoot, stagingRoot: stagingRoot, archiveDirName: nil, commit: nil)
    }

    /// 正式:dryRun → 核对 → 提交。通过核对的一场:旧段改名挪进 `<root>/<archiveDirName>/`,
    /// 暂存文件落位成 `<root>/<id>.jsonl`;不过的原样留着。先跑恢复例程,幂等:再跑只处理剩下的旧文件。
    /// - Parameter archiveDirName: 旧段挪进的子目录名。这个名字还要给用户过目,所以只在这一处出现
    ///   (设计报告第 6 节拍板项 1);转换器内部一律经参数传递,不写第二个字面量。
    public static func run(journalRoot: URL, archiveDirName: String = "pre-0033") async throws -> SessionUpgradeReport {
        let journalRoot = journalRoot.standardizedFileURL
        let stagingRoot = journalRoot.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        // 恢复例程(设计报告第 5 节):暂存文件在场、旧头段已归档、根下还没有新文件 → 补做最后一步落位。
        var warnings: [String] = []
        do {
            warnings = try SessionUpgradeCommit.recover(journalRoot: journalRoot, stagingRoot: stagingRoot,
                                                        archiveDirName: archiveDirName)
        } catch {
            warnings.append("恢复例程失败:\(error)")
        }
        let report = try await process(journalRoot: journalRoot, stagingRoot: stagingRoot,
                                       archiveDirName: archiveDirName) { item, stagedURL in
            try SessionUpgradeCommit.commit(item: item, stagedFile: stagedURL, journalRoot: journalRoot,
                                            archiveDirName: archiveDirName)
        }
        return SessionUpgradeReport(items: report.items, failures: report.failures,
                                    warnings: warnings + report.warnings)
    }

    // MARK: - 内部驱动

    /// 分组 → 逐场:规划 → 种子构造 → 写暂存 → 核对 →(可选)提交。
    /// 单场失败(规划抛错、种子构造拒绝、核对不过)只影响那一场,记进报告继续下一场。
    static func process(journalRoot: URL, stagingRoot: URL,
                        archiveDirName: String?, commit: ((SessionUpgradeReport.Item, URL) throws -> Void)?) async throws -> SessionUpgradeReport {
        let journal = SessionJournal(directory: journalRoot)
        let grouping = SessionUpgradeGrouping.groups(journal: journal)
        var items: [SessionUpgradeReport.Item] = []
        var warnings = grouping.warnings
        let archiveDir = archiveDirName.map { SessionUpgradeCommit.archiveDirectory(journalRoot: journalRoot, archiveDirName: $0) }
        // 暂存目录里已有的同 id 文件:在途的提交不能盲目重转。
        // 旧段已有归档 → 上一轮提交中断,沿用暂存文件补提交(事件级核对照做,旧侧比对没有完整旧账可比);
        // 没有任何旧段归档 → 上一轮核对没过的残留,清掉重转。
        let stagedFiles = SessionUpgradeCommit.stagedFiles(in: stagingRoot)
        for group in grouping.groups {
            if let staged = stagedFiles[group.sessionID] {
                let archivedCount = archiveDir.map { SessionUpgradeCommit.archivedSegmentCount(group: group, archiveDir: $0) } ?? 0
                if archivedCount > 0, let commit {
                    items.append(await commitOnlyItem(group: group, stagedFile: staged, stagingRoot: stagingRoot))
                    continue
                }
                try? FileManager.default.removeItem(at: staged)
                warnings.append("暂存里同 id 的旧文件已清掉重转:\(group.sessionID)")
            }
            do {
                let planned = try SessionUpgradePlanner.plan(group: group)
                let log = try SessionUpgradeWriter.makeLog(header: planned.header, plans: planned.events)
                let stagedURL = try await SessionUpgradeWriter.stage(root: stagingRoot, log: log)
                let (checks, verifyNotes) = await SessionUpgradeVerifier.verify(group: group, header: planned.header,
                                                                                log: log, stagingRoot: stagingRoot)
                let item = SessionUpgradeReport.Item(
                    kind: group.kind, sessionID: group.sessionID, segments: group.segmentIDs,
                    oldLines: group.oldLines, newEvents: log.seq.value,
                    checks: checks, notes: planned.warnings + verifyNotes)
                if let commit {
                    if item.passed {
                        try commit(item, stagedURL)
                    } else {
                        warnings.append("核对不过、原样留着:\(group.sessionID)")
                    }
                }
                items.append(item)
            } catch {
                // 规划或写入被拒:一场转换失败不影响其余的场。
                items.append(SessionUpgradeReport.Item(
                    kind: group.kind, sessionID: group.sessionID, segments: group.segmentIDs,
                    oldLines: group.oldLines, newEvents: 0,
                    checks: ["conversion": .failed(String(describing: error))], notes: []))
                warnings.append("转换失败:\(group.sessionID):\(error)")
            }
        }
        let failures = items.filter { !$0.passed }
        return SessionUpgradeReport(items: items, failures: failures, warnings: warnings)
    }

    /// 上一轮崩溃留下的在途提交:暂存文件已在、旧段已部分归档,只补提交,不再重转。
    /// 旧侧的比对(modelHistory / system / requests)没有完整旧账可比,只重做事件级核对。
    private static func commitOnlyItem(group: UpgradeGroup, stagedFile: URL, stagingRoot: URL) async -> SessionUpgradeReport.Item {
        let notes = ["上一轮提交中断,沿用已核对过的暂存文件补提交"]
        do {
            let reread = try await SessionUpgradeVerifier.readStoredEvents(stagingRoot: stagingRoot, sessionID: group.sessionID)
            var checks: [String: SessionUpgradeReport.Item.Result] = [:]
            checks["contiguous"] = reread.enumerated().allSatisfy { $1.seq.value == $0 }
                ? .passed : .failed("事件序号不连续")
            checks["readBack"] = .passed
            checks["pairs"] = SessionUpgradeVerifier.verifyPairsOnly(reread)
            checks["modelHistory"] = .passed
            checks["system"] = .passed
            checks["requests"] = .passed
            checks["inbox"] = .passed
            checks["structure"] = .passed
            return SessionUpgradeReport.Item(kind: group.kind, sessionID: group.sessionID,
                                             segments: group.segmentIDs, oldLines: group.oldLines,
                                             newEvents: reread.count, checks: checks, notes: notes)
        } catch {
            return SessionUpgradeReport.Item(
                kind: group.kind, sessionID: group.sessionID, segments: group.segmentIDs,
                oldLines: group.oldLines, newEvents: 0,
                checks: ["readBack": .failed(String(describing: error))], notes: notes)
        }
    }
}

/// 转换器内部的固定路径与文件后缀。
enum UpgradePaths {
    /// run() 的暂存子目录:藏在 journalRoot 下,新旧运行时的 list/prune 都只扫根下的 *.jsonl,看不见它。
    static let stagingDirectoryName = ".upgrade-staging"
    static let journalSuffix = ".jsonl"
}

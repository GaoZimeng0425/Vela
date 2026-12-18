import XCTest
import Foundation
import SessionCore
@testable import Session

// 本机真实数据的只读干跑(设计报告第 5 节):读 ~/.vela/sessions(纯只读),写到临时目录,
// 打印报告人工过目。只在环境变量 VELA_UPGRADE_DRYRUN=1 时执行:
//   VELA_UPGRADE_DRYRUN=1 swift test --filter SessionUpgradeTestsLocalDryRun
// 验收口径(ADR-0033 第 8 节第 4 步):本机文件全部转完、核对通过。

final class SessionUpgradeTestsLocalDryRun: XCTestCase {
    func testLocalDryRun() async throws {
        guard ProcessInfo.processInfo.environment["VELA_UPGRADE_DRYRUN"] == "1" else {
            throw XCTSkip("只读干跑要显式开启:VELA_UPGRADE_DRYRUN=1")
        }
        let journalRoot = URL(fileURLWithPath: NSString(string: "~/.vela/sessions").expandingTildeInPath,
                              isDirectory: true)
        guard FileManager.default.fileExists(atPath: journalRoot.path) else {
            throw XCTSkip("本机没有 \(journalRoot.path)")
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upgrade-dryrun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let report = try await SessionUpgrade.dryRun(journalRoot: journalRoot, stagingRoot: staging)

        let passed = report.items.filter(\.passed).count
        var line = "== 干跑报告 ==\n"
        line += "文件根:\(journalRoot.path)(只读)\n"
        line += "场数:\(report.items.count),通过 \(passed),失败 \(report.failures.count)\n"
        line += "旧行合计:\(report.items.reduce(0) { $0 + $1.oldLines }),事件合计:\(report.items.reduce(0) { $0 + $1.newEvents })\n"
        for item in report.items {
            let checks = item.checks.sorted { $0.key < $1.key }
                .map { key, result in
                    switch result {
                    case .passed: "\(key)=过"
                    case .failed(let reason): "\(key)=不过(\(reason))"
                    }
                }
                .joined(separator: " ")
            line += "- [\(item.kind.rawValue)] \(item.sessionID) 段 \(item.segments.count) 行 \(item.oldLines) → 事件 \(item.newEvents):\(checks)\n"
            for note in item.notes { line += "    · \(note)\n" }
        }
        for warning in report.warnings { line += "! \(warning)\n" }
        line += "== 结束 ==\n"
        FileHandle.standardError.write(Data(line.utf8))
        // xctest 子进程的 stderr 时有时无,报告同时落一份到临时文件,便于人工过目。
        let reportFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upgrade-dryrun-report.txt")
        try? line.write(to: reportFile, atomically: true, encoding: .utf8)
        FileHandle.standardError.write(Data("报告文件:\(reportFile.path)\n".utf8))

        // 场数随数据增长,不写死普查时的数字(2026-12-18 是 114 个文件、46 场):根目录下每一份
        // 旧文件都要被某一场会话认领,报告里的段也都要在盘上。
        let files = try FileManager.default.contentsOfDirectory(atPath: journalRoot.path)
            .filter { $0.hasSuffix(".jsonl") }
            .map { String($0.dropLast(".jsonl".count)) }
        let covered = Set(report.items.flatMap(\.segments))
        XCTAssertEqual(covered, Set(files), "有旧文件没被任何一场会话认领,或报告里的段在盘上不存在")
        XCTAssertFalse(files.isEmpty, "根目录下一份旧文件都没有,干跑没有意义")
        XCTAssertTrue(report.succeeded, "核对不过的场:\(report.failures.map(\.sessionID))")
    }

    /// 在临时目录里的副本上走正式转换,再按启动的次序把会话核心建起来(ADR-0033 第 11.6 节):接回最新一场对话、
    /// 切回候选、查账、保留期清理。~/.vela/sessions 只读(拷一份到临时目录),写只落在临时目录。同样要显式开启
    func testLocalUpgradeAndOpen() async throws {
        guard ProcessInfo.processInfo.environment["VELA_UPGRADE_DRYRUN"] == "1" else {
            throw XCTSkip("本机副本上的实跑要显式开启:VELA_UPGRADE_DRYRUN=1")
        }
        let source = URL(fileURLWithPath: NSString(string: "~/.vela/sessions").expandingTildeInPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("本机没有 \(source.path)") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("vela-upgrade-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = work.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: root)
        let fm = FileManager.default
        func files(_ dir: URL) -> Set<String> {
            Set(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") })
        }
        let before = files(root)
        guard !before.isEmpty else { throw XCTSkip("根目录下一份旧文件都没有,实跑没有意义") }

        let report = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(report.succeeded, "核对不过的场:\(report.failures.map(\.sessionID))")
        // 通过的场:旧文件挪进归档目录,新文件落在根下;暂存目录清空后不留
        let archive = root.appendingPathComponent(SessionUpgrade.archiveDirName, isDirectory: true)
        for segment in Set(report.items.filter(\.passed).flatMap(\.segments)) {
            XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent("\(segment).jsonl").path), "旧文件 \(segment) 没进归档目录")
        }
        let staging = root.appendingPathComponent(UpgradePaths.stagingDirectoryName, isDirectory: true)
        if let left = try? fm.contentsOfDirectory(atPath: staging.path), !left.isEmpty {
            XCTFail("暂存目录还留着 \(left.count) 项:\(left.prefix(10))")
        }
        // 幂等:再跑一次,没有什么可转
        let again = try await SessionUpgrade.run(journalRoot: root)
        XCTAssertTrue(again.items.isEmpty && again.warnings.isEmpty, "\(again.items.count) 场 \(again.warnings)")

        // 启动:建会话核心,接回最新一场有内容的主 Agent 对话
        let warnings = WarningBox()
        let sessions = try AgentSessions(root: root) { warnings.append($0) }
        let dialogues = await sessions.stored(kind: AgentSessions.dialogueKind)
        let tasks = await sessions.stored(kind: AgentSessions.taskKind)
        let latest = await sessions.latestDialogue()
        XCTAssertNotNil(latest, "转完却接不回任何一场对话")
        var candidates: [ResumableConversation] = []
        for snapshot in dialogues where snapshot.header.id != latest?.id {
            if let summary = await sessions.dialogueSummary(snapshot), summary.messageCount > 0 { candidates.append(summary) }
        }
        let hits = await sessions.search("的", in: DateInterval(start: .distantPast, end: Date()), limit: 10)
        // 保留期清理:先补后删的原料交给这里,只数不补(所以补不进的都留着)
        let box = SourceBox()
        await sessions.prune(ensureArchived: { collect in
            let sources = collect { _ in true }
            box.store(sources)
            return Set(sources.taskRuns.map(\.journalID))  // 一份都不算补进:都留着,只数不补
        })
        let sources = box.stored
        let after = files(root)
        var line = "== 实跑报告(副本) ==\n根:\(root.path)\n"
        line += "转换 \(report.items.count) 场(失败 \(report.failures.count)),警告 \(report.warnings.count) 条;再跑一次转 \(again.items.count) 场\n"
        line += "盘上:对话 \(dialogues.count) 场、任务 \(tasks.count) 场;接回 \(latest?.id ?? "无");切回候选 \(candidates.count) 场\n"
        if let latest {
            line += "接回的那场:事件 \(latest.snapshotEvents().count) 条,消息列表 \(AgentSessions.chatView(folding: latest.snapshotEvents())?.rows.count ?? -1) 行,"
            line += "收件口里没读 \(latest.inboxQueues.nextTurn.count + latest.inboxQueues.nextStep.count) 条\n"
        }
        line += "查「的」:\(hits.hits.count) 条\(hits.incomplete ? ",不全" : "")\n"
        line += "清理:文件 \(before.count) → \(after.count);交给对账 任务 \(sources?.taskRuns.count ?? 0) 份、检查点 \(sources?.checkpoints.count ?? 0) 个\n"
        line += "会话核心的告警 \(warnings.count) 条\n"
        for warning in warnings.all.prefix(20) { line += "  · \(warning)\n" }
        line += "== 结束 ==\n"
        FileHandle.standardError.write(Data(line.utf8))
        try? line.write(to: fm.temporaryDirectory.appendingPathComponent("vela-upgrade-e2e-report.txt"), atomically: true, encoding: .utf8)
    }
}

/// 给 @Sendable 闭包用的两个盒子
private final class WarningBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ text: String) { lock.withLock { items.append(text) } }
    var count: Int { lock.withLock { items.count } }
    var all: [String] { lock.withLock { items } }
}

private final class SourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ArchiveSources?
    func store(_ sources: ArchiveSources) { lock.withLock { value = sources } }
    var stored: ArchiveSources? { lock.withLock { value } }
}

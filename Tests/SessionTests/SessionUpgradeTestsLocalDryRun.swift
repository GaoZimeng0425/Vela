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
}

import Foundation

// 提交(设计报告第 5 节):核对通过才动旧文件。顺序(每场):
// ① 暂存文件已过核对 → ② 非头旧段逐个 rename 挪进归档目录 → ③ 头段挪进归档 → ④ 暂存文件落位成
// `<root>/<id>.jsonl`。③→④ 之间崩溃由恢复例程兜底:run() 开头扫暂存目录,若归档里已有头段而根下
// 还没有新文件 → 补做 ④。挪不删的理由:一次性翻译,核对虽严,留一层「搬家不删除」的后悔药;
// 新旧运行时的 list()/prune 都只扫根下 *.jsonl,归档子目录天然不可见,零适配成本,想清掉删目录即可。
// 附件目录(`<root>/<id>/`,录音与截图)随同名记录文件一起挪:转出的插件载荷里记的是文件名,
// 挪走后归档目录里「记录 + 附件」仍然配对,翻记录可溯源。
// 挪旧段挪到一半崩溃(头段还在根下):暂存文件保留,下一次 run 按分组重遇这场,走「补提交」
// (沿用已核对过的暂存文件,不再重转——部分旧段已归档,重转反而拼不全)。

enum SessionUpgradeCommit {
    static func archiveDirectory(journalRoot: URL, archiveDirName: String) -> URL {
        journalRoot.appendingPathComponent(archiveDirName, isDirectory: true)
    }

    /// 暂存目录里的 <id>.jsonl,按会话 id。
    static func stagedFiles(in stagingRoot: URL) -> [String: URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path) else { return [:] }
        var result: [String: URL] = [:]
        for name in names where name.hasSuffix(UpgradePaths.journalSuffix) {
            result[String(name.dropLast(UpgradePaths.journalSuffix.count))] = stagingRoot.appendingPathComponent(name)
        }
        return result
    }

    /// 这场的旧段里已经归档的个数(判断是否在途提交)。
    static func archivedSegmentCount(group: UpgradeGroup, archiveDir: URL) -> Int {
        group.segmentIDs.filter {
            FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("\($0)\(UpgradePaths.journalSuffix)").path)
        }.count
    }

    /// 恢复例程:暂存文件在场、归档里已有头段、根下还没有新文件 → 补做最后一步落位。幂等。
    static func recover(journalRoot: URL, stagingRoot: URL, archiveDirName: String) throws -> [String] {
        var notes: [String] = []
        let archiveDir = archiveDirectory(journalRoot: journalRoot, archiveDirName: archiveDirName)
        for (id, staged) in stagedFiles(in: stagingRoot) {
            let finalURL = journalRoot.appendingPathComponent("\(id)\(UpgradePaths.journalSuffix)")
            guard !FileManager.default.fileExists(atPath: finalURL.path) else { continue }
            let archived = archiveDir.appendingPathComponent("\(id)\(UpgradePaths.journalSuffix)")
            guard FileManager.default.fileExists(atPath: archived.path) else { continue }
            try FileManager.default.moveItem(at: staged, to: finalURL)
            notes.append("恢复:补做落位 \(id)")
        }
        return notes
    }

    /// 落位一场已核对通过的会话:旧段(旧→新,头段最后)连同附件目录挪进归档,暂存文件落位成
    /// 根下的 `<id>.jsonl`。已归档过的段跳过(在途提交重入)。
    static func commit(item: SessionUpgradeReport.Item, stagedFile: URL, journalRoot: URL,
                       archiveDirName: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedFile.path) else {
            throw CocoaError(.fileNoSuchFile,
                             userInfo: [NSFilePathErrorKey: stagedFile.path])
        }
        let archiveDir = archiveDirectory(journalRoot: journalRoot, archiveDirName: archiveDirName)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        for segment in item.segments {
            try archive(segment: segment, from: journalRoot, to: archiveDir)
        }
        let finalURL = journalRoot.appendingPathComponent("\(item.sessionID)\(UpgradePaths.journalSuffix)")
        guard !fm.fileExists(atPath: finalURL.path) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: finalURL.path])
        }
        try fm.moveItem(at: stagedFile, to: finalURL)
    }

    /// 挪一段(记录文件 + 附件目录);不在了(已归档)跳过。
    private static func archive(segment: String, from journalRoot: URL, to archiveDir: URL) throws {
        let fm = FileManager.default
        let record = journalRoot.appendingPathComponent("\(segment)\(UpgradePaths.journalSuffix)")
        if fm.fileExists(atPath: record.path) {
            try fm.moveItem(at: record, to: archiveDir.appendingPathComponent(record.lastPathComponent))
        }
        let attachments = journalRoot.appendingPathComponent(segment, isDirectory: true)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: attachments.path, isDirectory: &isDirectory), isDirectory.boolValue {
            let target = archiveDir.appendingPathComponent(segment, isDirectory: true)
            if !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: attachments, to: target)
            }
        }
    }
}

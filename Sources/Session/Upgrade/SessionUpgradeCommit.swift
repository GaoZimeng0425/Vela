import Foundation

// 提交(设计报告第 5 节):核对通过才动旧文件。顺序(每场):
// ① 暂存文件已过核对 → ② 写提交计划清单(原子:临时文件再改名)→ ③ 清单里的段逐个挪进归档目录
// (每段先挪附件目录、再挪记录文件)→ ④ 暂存文件落位成 `<root>/<id>.jsonl` → ⑤ 清掉清单。
// 崩溃恢复只信清单,不信重新分组:归档目录里的段不在根下,重新分组拼出来的链是截短的账,
// 拿它当依据会把截短的账当整本重转。run() 开头按暂存目录里的暂存文件走:
// - 有可信清单:根下已有 `<id>.jsonl` 的清掉暂存残留;还没落位的把清单里仍在根下的段与附件目录
//   接着挪进归档(含「记录已归档、附件目录还在根下」的补挪),然后落位。
// - 没有可信清单(缺清单、verified 不是 true、id 对不上):删掉,按正常流程重转——它可能没核对过,
//   或核对没过。
// 挪不删的理由:一次性翻译,核对虽严,留一层「搬家不删除」的后悔药。归档目录与暂存目录不能交给
// 保留期:`SessionJournal.prune` 对根下每个目录按龄清理(附件目录那一支),已明确跳过这两个目录
// (名字取自 `SessionUpgrade.archiveDirName` 与 `UpgradePaths.stagingDirectoryName`)。
// 附件目录(`<root>/<id>/`,录音与截图)随同名记录文件一起挪:转出的插件载荷里记的是文件名,
// 挪走后归档目录里「记录 + 附件」仍然配对,翻记录可溯源。

/// 一场会话的提交计划清单:恢复例程的唯一依据。
struct SessionUpgradePlan: Codable, Equatable {
    let sessionID: String
    /// 全部旧段 id,旧→新
    let segments: [String]
    /// 只写 true;缺失或不是 true 的清单不信任
    let verified: Bool
}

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

    // MARK: - 计划清单

    /// 原子写一份清单(临时文件再改名);已有的同名清单先删(重入时重写)。清单连同它所在的目录
    /// 刷到盘上才返回:动任何旧文件之前它必须已经落盘。
    static func writePlan(_ plan: SessionUpgradePlan, to stagingRoot: URL) throws {
        let fm = FileManager.default
        let target = stagingRoot.appendingPathComponent("\(plan.sessionID)\(UpgradePaths.planSuffix)")
        try? fm.removeItem(at: target)
        let tmp = stagingRoot.appendingPathComponent("\(plan.sessionID)\(UpgradePaths.planSuffix).\(UUID().uuidString).tmp")
        try JSONEncoder().encode(plan).write(to: tmp)
        try syncDurable(tmp)
        try fm.moveItem(at: tmp, to: target)
        try syncDurable(stagingRoot)
    }

    /// 读一份清单;解不开、verified 不是 true 或 id 对不上都算没有。
    static func readPlan(id: String, in stagingRoot: URL) -> SessionUpgradePlan? {
        let url = stagingRoot.appendingPathComponent("\(id)\(UpgradePaths.planSuffix)")
        guard let data = try? Data(contentsOf: url),
              let plan = try? JSONDecoder().decode(SessionUpgradePlan.self, from: data),
              plan.verified, plan.sessionID == id else { return nil }
        return plan
    }

    static func removePlan(id: String, in stagingRoot: URL) {
        try? FileManager.default.removeItem(at: stagingRoot.appendingPathComponent("\(id)\(UpgradePaths.planSuffix)"))
    }

    // MARK: - 恢复例程

    /// 按暂存目录里的在途提交走一遍,幂等。返回给人看的说明。
    static func recover(journalRoot: URL, stagingRoot: URL, archiveDirName: String) throws -> [String] {
        var notes: [String] = []
        let fm = FileManager.default
        let archiveDir = archiveDirectory(journalRoot: journalRoot, archiveDirName: archiveDirName)
        for (id, staged) in stagedFiles(in: stagingRoot) {
            let plan = readPlan(id: id, in: stagingRoot)
            guard let plan else {
                // 没有可信清单的暂存文件一律不信任:删掉,按正常流程重转(它可能没核对过,或核对没过)。
                try fm.removeItem(at: staged)
                removePlan(id: id, in: stagingRoot)
                notes.append("暂存里没有可信清单,已清掉重转:\(id)")
                continue
            }
            let finalURL = journalRoot.appendingPathComponent("\(id)\(UpgradePaths.journalSuffix)")
            // 「已落位」的判定必须是新格式文件(首行会话头):提交进行到一半时,根下的 <id>.jsonl
            // 可能还是没挪走的旧格式头段,同名同后缀,只有内容能区分。
            if fm.fileExists(atPath: finalURL.path), SessionUpgradeGrouping.looksLikeEventLogFile(finalURL) {
                // 已落位:只清暂存残留。
                try fm.removeItem(at: staged)
                removePlan(id: id, in: stagingRoot)
                notes.append("恢复:清掉已落位会话的暂存残留 \(id)")
                continue
            }
            // 在途提交:清单里仍在根下的段与附件目录接着挪进归档(含「记录已归档、附件目录还在根下」
            // 的补挪),然后落位。
            for segment in plan.segments {
                try archive(segment: segment, from: journalRoot, to: archiveDir)
            }
            try settleMoves(journalRoot: journalRoot, archiveDir: archiveDir)
            try fm.moveItem(at: staged, to: finalURL)
            try syncDurable(journalRoot)
            removePlan(id: id, in: stagingRoot)
            notes.append("恢复:补做提交 \(id)")
        }
        // 暂存文件已经不在(落位后没来得及清)的孤儿清单:清掉;写清单中途崩在改名之前留下的
        // 临时文件也清掉,暂存目录才可能被删空。
        if let names = try? fm.contentsOfDirectory(atPath: stagingRoot.path) {
            let staged = stagedFiles(in: stagingRoot)
            for name in names where name.hasSuffix(UpgradePaths.planSuffix) {
                let id = String(name.dropLast(UpgradePaths.planSuffix.count))
                if staged[id] == nil {
                    removePlan(id: id, in: stagingRoot)
                }
            }
            for name in names where name.contains("\(UpgradePaths.planSuffix).") && name.hasSuffix(".tmp") {
                try? fm.removeItem(at: stagingRoot.appendingPathComponent(name))
            }
        }
        return notes
    }

    // MARK: - 提交

    /// 落位一场已核对通过的会话:先写计划清单(恢复的唯一依据),再把清单里的段逐个挪进归档,
    /// 暂存文件落位成根下的 `<id>.jsonl`,最后清掉清单。
    static func commit(item: SessionUpgradeReport.Item, stagedFile: URL, journalRoot: URL,
                       stagingRoot: URL, archiveDirName: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedFile.path) else {
            throw CocoaError(.fileNoSuchFile,
                             userInfo: [NSFilePathErrorKey: stagedFile.path])
        }
        // 动任何旧文件之前先写清单;写失败就不动旧文件。
        try writePlan(SessionUpgradePlan(sessionID: item.sessionID, segments: item.segments, verified: true),
                      to: stagingRoot)
        let archiveDir = archiveDirectory(journalRoot: journalRoot, archiveDirName: archiveDirName)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        for segment in item.segments {
            try archive(segment: segment, from: journalRoot, to: archiveDir)
        }
        // 旧段挪进归档的目录项先落盘,暂存文件才落位:头段与新文件同名,落位的目录项若比挪走的
        // 先持久,断电后归档里的头段就没了一行(只剩新格式那一份)。
        try settleMoves(journalRoot: journalRoot, archiveDir: archiveDir)
        let finalURL = journalRoot.appendingPathComponent("\(item.sessionID)\(UpgradePaths.journalSuffix)")
        guard !fm.fileExists(atPath: finalURL.path) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: finalURL.path])
        }
        try fm.moveItem(at: stagedFile, to: finalURL)
        try syncDurable(journalRoot)
        removePlan(id: item.sessionID, in: stagingRoot)
    }

    /// 把一个文件或目录刷到盘上(数据与目录项)。清单与挪动的先后次序要在断电之后也站得住:
    /// 清单不落盘就挪旧文件,断电后可能清单没了、旧段却已挪走,下一轮只能按截短的账重转。
    private static func syncDurable(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw durabilityFailure("open", url) }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw durabilityFailure("fsync", url) }
    }

    /// 挪动之后的两个目录(日志根与归档)各刷一次。
    private static func settleMoves(journalRoot: URL, archiveDir: URL) throws {
        try syncDurable(archiveDir)
        try syncDurable(journalRoot)
    }

    private static func durabilityFailure(_ what: String, _ url: URL) -> Error {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                       userInfo: [NSLocalizedDescriptionKey: "session upgrade: \(what) \(url.path) failed (errno \(code))"])
    }

    /// 挪一段:先附件目录、再记录文件(挪到一半崩溃时,「记录还在根下、附件已归档」由恢复例程的
    /// 主循环补齐;反过来「记录已归档、附件还在根下」也在这里兜住)。不在了的跳过(在途重入)。
    private static func archive(segment: String, from journalRoot: URL, to archiveDir: URL) throws {
        let fm = FileManager.default
        let attachments = journalRoot.appendingPathComponent(segment, isDirectory: true)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: attachments.path, isDirectory: &isDirectory), isDirectory.boolValue {
            let target = archiveDir.appendingPathComponent(segment, isDirectory: true)
            if !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: attachments, to: target)
            }
        }
        let record = journalRoot.appendingPathComponent("\(segment)\(UpgradePaths.journalSuffix)")
        if fm.fileExists(atPath: record.path) {
            try fm.moveItem(at: record, to: archiveDir.appendingPathComponent(record.lastPathComponent))
        }
    }
}

import Foundation

/// 添加、更新仓库之后给用户看的
public struct PluginRepositoryReport: Sendable, Equatable {
    public let repository: PluginRepository
    public var added: [String] = []
    /// 仓库里没有了的
    public var missing: [String] = []
    /// 没登记上的:插件名(或目录名)→ 原因
    public var skipped: [String: String] = [:]
    /// 认可过、要跑的命令变了的
    public var paused: [String] = []
    public var alreadyLatest = false
}

/// 拉好、扫好、还没落地的一次更新
public struct PluginRepositoryUpdate: Sendable {
    let repository: PluginRepository
    fileprivate let staging: URL
    fileprivate let snapshot: Snapshot
    /// GitHub 的:拉到的提交号;本机文件夹没有
    fileprivate let commit: String?
}

/// 一次添加、更新手里的那份仓库内容
private struct Snapshot: Sendable {
    /// 扫的目录
    let directory: URL
    var scanned: ScannedRepository
    /// 仓库里这个目录的插件记成什么来源
    let source: @Sendable (_ path: String) -> PluginSource
    /// GitHub 的要把代码拷走
    let copies: Bool
}

extension PluginStore {
    /// 加一个仓库:只下载、登记,里面的插件都关着,不运行任何东西
    public func add(_ source: PluginSource) async throws -> PluginRepositoryReport {
        let repository = source.repository
        try claim(repository)
        defer { release(repository) }
        guard records(of: repository).isEmpty else { throw Self.alreadyAdded }
        let staging = try makeStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let snapshot: Snapshot
        switch source {
        case let .folder(path, _):
            snapshot = try folderSnapshot(path)
        case let .github(github):
            let deadline = fetcher.deadline()
            let resolved = try await fetcher.resolve(repo: github.repo, ref: github.ref, path: github.path,
                                                     scratch: staging, deadline: deadline)
            let scope = resolved.path.isEmpty ? nil : resolved.path
            snapshot = try await download(github.repo, resolved: resolved, scope: scope, into: staging, deadline: deadline)
        }
        try Task.checkCancellation()
        guard !snapshot.scanned.plugins.isEmpty else {
            throw PluginStoreError.repository("这里没有插件:找不到 .claude-plugin/plugin.json,也没有 .mcp.json。")
        }
        var report = PluginRepositoryReport(repository: repository, skipped: snapshot.scanned.skipped)
        report.added = try register(snapshot.scanned.plugins, of: snapshot, staging: staging, skipped: &report.skipped)
        return report
    }

    /// 更新的第一步:GitHub 的拉最新的一份,本机文件夹的重新扫一遍。只读不写,要等网络,期间别的操作照做。
    /// 拉成了的要交给 `applyUpdate`:临时目录与「正在更新」都由它收
    public func fetchUpdate(_ repository: PluginRepository) async throws -> PluginRepositoryUpdate {
        try claim(repository)
        do {
            guard let first = records(of: repository).first else { throw PluginStoreError.repository("没有添加过这个仓库。") }
            let staging = try makeStaging()
            do {
                return try await fetch(first.record.source, of: repository, into: staging)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        } catch {
            release(repository)
            throw error
        }
    }

    /// 第二步:落地;参数与 data 留着。记录在这里重新读——拉取那会儿仓库可能移除了,开关、参数可能改过。
    /// 提交号没变的只补登记还没登记的。`willReplace`:换代码之前叫一次,给出要先停的插件
    public func applyUpdate(_ update: PluginRepositoryUpdate,
                            willReplace: @Sendable ([String]) async -> Void) async throws -> PluginRepositoryReport {
        let (repository, staging) = (update.repository, update.staging)
        defer {
            try? FileManager.default.removeItem(at: staging)
            release(repository)
        }
        let existing = records(of: repository)
        guard !existing.isEmpty else { throw PluginStoreError.repository("更新时它被移除了。") }
        let sameCommit = update.commit.map { commit in
            existing.allSatisfy { entry in
                if case let .github(source) = entry.record.source { source.commit == commit } else { false }
            }
        }
        if sameCommit == true { return try registerMissing(update.snapshot, of: repository, staging: staging) }
        return try await apply(update.snapshot, to: repository, staging: staging, willReplace: willReplace)
    }

    /// 两步接着做
    func update(_ repository: PluginRepository,
                willReplace: @Sendable ([String]) async -> Void) async throws -> PluginRepositoryReport {
        try await applyUpdate(fetchUpdate(repository), willReplace: willReplace)
    }

    private func fetch(_ recorded: PluginSource, of repository: PluginRepository,
                       into staging: URL) async throws -> PluginRepositoryUpdate {
        switch recorded {
        case .folder:
            guard case let .folder(root) = repository else { throw PluginStoreError.repository("没有添加过这个仓库。") }
            return try PluginRepositoryUpdate(repository: repository, staging: staging, snapshot: folderSnapshot(root),
                                              commit: nil)
        case let .github(github):
            let deadline = fetcher.deadline()
            let resolved = try await fetcher.resolve(repo: github.repo, ref: github.ref, path: "",
                                                     scratch: staging, deadline: deadline)
            let snapshot = try await download(github.repo, resolved: resolved, scope: github.scope, into: staging,
                                              deadline: deadline)
            return PluginRepositoryUpdate(repository: repository, staging: staging, snapshot: snapshot,
                                          commit: resolved.commit)
        }
    }

    /// 移除整个仓库:里面插件的目录(登记、代码、data)挪进废纸篓;本机文件夹本身不动。先停插件再调
    public func remove(_ repository: PluginRepository) throws -> [String] {
        let names = records(of: repository).map(\.name)
        for name in names {
            try trash(folder(name))
        }
        return names
    }

    private static var alreadyAdded: PluginStoreError {
        .repository("已经加过了,要新的一份点「更新」。")
    }

    private func claim(_ repository: PluginRepository) throws(PluginStoreError) {
        if busy.contains(where: { $0.isSame(as: repository) }) { throw .repository("这个仓库正在添加或更新,等它做完。") }
        busy.append(repository)
    }

    private func release(_ repository: PluginRepository) {
        busy.removeAll { $0.isSame(as: repository) }
    }

    private func records(of repository: PluginRepository) -> [(name: String, record: PluginRecord)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap { name in
            guard let record = try? load(name), record.source.repository.isSame(as: repository) else { return nil }
            return (name, record)
        }
    }

    private func folderSnapshot(_ path: String) throws(PluginStoreError) -> Snapshot {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard isDirectory(directory) else { throw .repository("找不到文件夹 \(path)") }
        return Snapshot(
            directory: directory, scanned: PluginRepositoryScanner.scan(directory, rootName: directory.lastPathComponent),
            source: { inner in
                inner.isEmpty ? .folder(path) : .folder(directory.appendingPathComponent(inner).path, repository: path)
            },
            copies: false
        )
    }

    private func download(_ repo: String, resolved: PluginRemoteRefs.Resolved, scope: String?, into staging: URL,
                          deadline: ContinuousClock.Instant) async throws -> Snapshot {
        let checkout = staging.appendingPathComponent("repository", isDirectory: true)
        try await fetcher.checkout(repo: repo, commit: resolved.commit, into: checkout, scratch: staging, deadline: deadline)
        let directory = scope.map { checkout.appendingPathComponent($0, isDirectory: true) } ?? checkout
        let inside = PluginDirectory(root: checkout).list(scope ?? "") != nil
        guard inside else { throw PluginStoreError.repository("仓库里没有「\(scope ?? "")」这个目录。") }
        let name = (scope ?? repo).split(separator: "/").last.map(String.init) ?? repo
        return Snapshot(
            directory: directory, scanned: PluginRepositoryScanner.scan(directory, rootName: name.lowercased()),
            source: { inner in
                let path = [scope, inner].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "/")
                return .github(PluginSource.GitHub(repo: repo, path: path, ref: resolved.ref,
                                                   commit: resolved.commit, scope: scope))
            },
            copies: true
        )
    }

    /// 全部备好了才逐个改名到位;中间哪一步失败,已经到位的退掉
    private func register(_ plugins: [ScannedPlugin], of snapshot: Snapshot, staging: URL,
                          skipped: inout [String: String]) throws -> [String] {
        var ready: [String] = []
        let installedAt = ISO8601DateFormatter().string(from: Date())
        for plugin in plugins {
            if !PluginName.isValid(plugin.name) {
                skipped[PluginText.line(plugin.name)] = PluginManifestError.invalidName(plugin.name).message
            } else if ready.contains(plugin.name) {
                skipped[plugin.path] = "仓库里有两个插件都叫「\(plugin.name)」"
            } else if FileManager.default.fileExists(atPath: folder(plugin.name).path) {
                let owner = (try? load(plugin.name))?.source.label ?? folder(plugin.name).path
                skipped[plugin.name] = PluginStoreError.alreadyInstalled(name: plugin.name, source: owner).message
            } else {
                let prepared = staging.appendingPathComponent("new/\(plugin.name)", isDirectory: true)
                let record = PluginRecord(title: plugin.manifest?.title, source: snapshot.source(plugin.path),
                                          installedAt: installedAt, enabled: false)
                try prepare(plugin.name, record: record, in: prepared)
                if snapshot.copies {
                    try PluginCode.copy(try directory(of: plugin, in: snapshot), to: prepared.appendingPathComponent("code"))
                }
                ready.append(plugin.name)
            }
        }
        var moved: [String] = []
        do {
            for name in ready {
                try FileManager.default.moveItem(at: staging.appendingPathComponent("new/\(name)"), to: folder(name))
                moved.append(name)
            }
        } catch {
            moved.forEach { try? FileManager.default.removeItem(at: folder($0)) }
            throw error
        }
        return moved
    }

    /// 拷之前再核一次:要拷的目录(链接指过去的地方)在这份仓库里面
    private func directory(of plugin: ScannedPlugin, in snapshot: Snapshot) throws(PluginStoreError) -> URL {
        if plugin.path.isEmpty { return snapshot.directory }
        guard PluginDirectory(root: snapshot.directory).list(plugin.path) != nil else {
            throw .repository("「\(plugin.path)」指到仓库外面了,没有装。")
        }
        return snapshot.directory.appendingPathComponent(plugin.path, isDirectory: true)
    }

    private func apply(_ snapshot: Snapshot, to repository: PluginRepository, staging: URL,
                       willReplace: @Sendable ([String]) async -> Void) async throws -> PluginRepositoryReport {
        var report = PluginRepositoryReport(repository: repository, skipped: snapshot.scanned.skipped)
        let (found, remaining) = match(snapshot, with: repository)
        if snapshot.copies {
            for (name, plugin) in found {
                try PluginCode.copy(try directory(of: plugin, in: snapshot),
                                    to: staging.appendingPathComponent("code/\(name)", isDirectory: true))
            }
        }
        try Task.checkCancellation()
        if snapshot.copies { await willReplace(records(of: repository).map(\.name)) }
        // 停插件那会儿开关、参数可能被改过:记录重新读
        for (name, record) in records(of: repository) {
            let plugin = found[name]
            let source = plugin.map { snapshot.source($0.path) } ?? gone(record.source, snapshot: snapshot)
            if snapshot.copies { try replaceCode(of: name, with: plugin == nil ? nil : "code/\(name)", staging: staging) }
            try save(record.with(source: source), name: name, in: folder(name))
            if let plugin {
                if let approved = record.approved, plugin.manifest?.fingerprint != approved { report.paused.append(name) }
            } else {
                report.missing.append(name)
            }
        }
        report.added = try register(remaining, of: snapshot, staging: staging, skipped: &report.skipped)
        return report
    }

    /// 扫到的里哪些是已经登记的,哪些还没有
    private func match(_ snapshot: Snapshot,
                       with repository: PluginRepository) -> (found: [String: ScannedPlugin], rest: [ScannedPlugin]) {
        var remaining = snapshot.scanned.plugins
        var found: [String: ScannedPlugin] = [:]
        for (name, record) in records(of: repository) {
            // 先按名字对;清单坏了读不出名字的按目录对
            let index = remaining.firstIndex { $0.name == name }
                ?? remaining.firstIndex { $0.manifest == nil && snapshot.source($0.path).label == record.source.label }
            if let index { found[name] = remaining.remove(at: index) }
        }
        return (found, remaining)
    }

    /// 提交号没变:已经登记的不动,只把上回没登记上的补进来(重名的那个可能删掉了)
    private func registerMissing(_ snapshot: Snapshot, of repository: PluginRepository,
                                 staging: URL) throws -> PluginRepositoryReport {
        var report = PluginRepositoryReport(repository: repository, skipped: snapshot.scanned.skipped)
        report.added = try register(match(snapshot, with: repository).rest, of: snapshot, staging: staging,
                                    skipped: &report.skipped)
        report.alreadyLatest = report.added.isEmpty
        return report
    }

    /// 仓库里没有了的:目录照旧记着,提交号跟上
    private func gone(_ old: PluginSource, snapshot: Snapshot) -> PluginSource {
        guard case let .github(previous) = old, case let .github(latest) = snapshot.source("") else { return old }
        return .github(PluginSource.GitHub(repo: latest.repo, path: previous.path, ref: latest.ref,
                                           commit: latest.commit, scope: latest.scope))
    }

    /// 旧的挪进临时目录(跟着一起删),新的改名到位;`new` 为 nil = 只挪走
    private func replaceCode(of name: String, with new: String?, staging: URL) throws {
        let manager = FileManager.default
        let code = folder(name).appendingPathComponent("code")
        let old = staging.appendingPathComponent("old/\(name)", isDirectory: true)
        try makeDirectory(old.deletingLastPathComponent())
        let had = isDirectory(code)
        if had { try manager.moveItem(at: code, to: old) }
        guard let new else { return }
        do {
            try manager.moveItem(at: staging.appendingPathComponent(new, isDirectory: true), to: code)
        } catch {
            if had { try? manager.moveItem(at: old, to: code) }
            throw error
        }
    }
}

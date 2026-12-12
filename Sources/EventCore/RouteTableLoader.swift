import Foundation

/// 一次加载的结果:现在生效的表、它从哪来、这次加载发现的问题(错误 + 警告)。
public struct RouteTableLoad: Sendable, Equatable {
    public enum Origin: Sendable, Equatable {
        /// app 内建的默认表(用户表不存在)
        case builtin
        /// 用户表(~/.vela/routes.json),校验通过
        case user
        /// 用户表读不出或有错误,沿用上一份有效的表(启动时即默认表)
        case previous
    }

    public let table: RouteTable
    public let origin: Origin
    public let problems: [EventCoreProblem]
}

/// 路由表加载器(ADR-0023 第 8 条):内建默认表 + 可选用户表(存在就整份替换,不逐条合并)+ app 规则。
/// 用户表读不出或有错误 → 继续用上一份有效的表并给出问题说明;支持热重载与目录监视。
public final class RouteTableLoader: @unchecked Sendable {
    public let defaultTable: RouteTable
    public let userTableURL: URL?
    private let rules: [RouteRule]
    private let lock = NSLock()
    private var lastValid: RouteTable
    /// 监视器上次看到的用户表内容(nil = 文件不存在);内容没变的目录事件不触发重载
    private var lastSeenContent: Data??
    private var watcher: DirectoryWatcher?

    public init(defaultTable: RouteTable, userTableURL: URL?, rules: [RouteRule] = []) {
        self.defaultTable = defaultTable
        self.userTableURL = userTableURL
        self.rules = rules
        self.lastValid = defaultTable
    }

    /// 现在生效的表
    public var current: RouteTable { lock.withLock { lastValid } }

    /// 重新读用户表并校验;失败保留上一份有效的表。启动时调一次就是初次加载。
    @discardableResult
    public func reload() -> RouteTableLoad {
        let content = userTableURL.flatMap { try? Data(contentsOf: $0) }
        return lock.withLock {
            lastSeenContent = .some(content)
            return apply(content)
        }
    }

    /// 监视用户表所在目录:文件被新建、替换(原子写)、删除或原地改写都会触发重载;
    /// 内容没变的目录事件(如同目录日志库的写入)忽略。回调在后台队列上。
    public func startWatching(onReload: @escaping @Sendable (RouteTableLoad) -> Void) {
        guard let url = userTableURL else { return }
        let watcher = DirectoryWatcher(file: url) { [weak self] in
            guard let self, let load = self.reloadIfChanged() else { return }
            onReload(load)
        }
        lock.withLock {
            self.watcher?.stop()
            self.watcher = watcher
        }
        watcher.start()
    }

    public func stopWatching() {
        lock.withLock {
            watcher?.stop()
            watcher = nil
        }
    }

    private func reloadIfChanged() -> RouteTableLoad? {
        let content = userTableURL.flatMap { try? Data(contentsOf: $0) }
        return lock.withLock {
            if case .some(let seen) = lastSeenContent, seen == content { return nil }
            lastSeenContent = .some(content)
            return apply(content)
        }
    }

    /// 在锁内调用
    private func apply(_ content: Data?) -> RouteTableLoad {
        guard let content else {
            // 用户表不存在:用默认表(内建表有错也只能用它,问题照报)
            lastValid = defaultTable
            return RouteTableLoad(table: defaultTable, origin: .builtin,
                                  problems: RouteValidator.validate(defaultTable, rules: rules))
        }
        let name = userTableURL?.lastPathComponent ?? "routes.json"
        let candidate: RouteTable
        do {
            candidate = try JSONDecoder().decode(RouteTable.self, from: content)
        } catch {
            return RouteTableLoad(table: lastValid, origin: .previous, problems: [
                .error("用户路由表 \(name) 读不出(\(Self.describe(error))),继续用上一份有效的路由表"),
            ])
        }
        let problems = RouteValidator.validate(candidate, rules: rules)
        guard !problems.contains(where: { $0.severity == .error }) else {
            return RouteTableLoad(table: lastValid, origin: .previous, problems: problems + [
                .error("用户路由表 \(name) 校验没通过,继续用上一份有效的路由表"),
            ])
        }
        lastValid = candidate
        return RouteTableLoad(table: candidate, origin: .user, problems: problems)
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let context): return context.debugDescription
        case DecodingError.keyNotFound(let key, _): return "缺字段 \(key.stringValue)"
        case DecodingError.typeMismatch(_, let context): return "字段类型不对:\(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case DecodingError.valueNotFound(_, let context): return "字段为空:\(context.codingPath.map(\.stringValue).joined(separator: "."))"
        default: return error.localizedDescription
        }
    }
}

/// 监视一个文件所在的目录(新建、改名替换、删除)和文件本身(原地改写),
/// 有动静就在短暂合并后回调一次。目录事件后重新挂上文件监视(文件可能被换成了新的 inode)。
final class DirectoryWatcher: @unchecked Sendable {
    private let file: URL
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "vela.eventcore.routes-watch")
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var pending = false

    init(file: URL, onChange: @escaping @Sendable () -> Void) {
        self.file = file
        self.onChange = onChange
    }

    func start() {
        queue.sync {
            directorySource = makeSource(path: file.deletingLastPathComponent().path, events: [.write, .rename, .delete])
            attachFileSource()
        }
    }

    func stop() {
        queue.sync {
            directorySource?.cancel()
            fileSource?.cancel()
            directorySource = nil
            fileSource = nil
        }
    }

    /// 在 queue 上调用
    private func attachFileSource() {
        fileSource?.cancel()
        fileSource = makeSource(path: file.path, events: [.write, .extend, .rename, .delete])
    }

    private func makeSource(path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in self?.changed() }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// 在 queue 上调用:合并 50ms 内的连串事件
    private func changed() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, self.directorySource != nil else { return }
            self.pending = false
            self.attachFileSource()
            self.onChange()
        }
    }
}

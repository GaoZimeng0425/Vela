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
    /// 这次读到的用户表被应用补过几行(见 `RouteTableLoader.completing`)
    public var completed = false
}

/// 路由表加载器(ADR-0023 第 8 条):内建默认表 + 可选用户表(存在就整份替换,不逐条合并)+ app 规则。
/// 用户表读不出或有错误 → 继续用上一份有效的表并给出问题说明;支持热重载与目录监视。
public final class RouteTableLoader: @unchecked Sendable {
    /// 用户表不存在时用的表(锁内读写;app 认得的节点变了由 replaceDefaults 换)
    public var defaultTable: RouteTable { lock.withLock { builtin } }
    private var builtin: RouteTable
    public let userTableURL: URL?
    /// app 交来的规则(锁内读写;入口配置变了由 replaceRules 换)
    private var rules: [RouteRule]
    /// 应用给的补全:用户表解码后、校验前过一道,把它没写的那部分按默认接上。默认表不过
    private let completing: @Sendable (RouteTable) -> RouteTable
    private let lock = NSLock()
    private var lastValid: RouteTable
    /// 监视器上次看到的用户表指纹(nil = 还没看过);指纹没变的目录事件不读文件
    private var lastSeen: FileFingerprint?
    private var watcher: DirectoryWatcher?

    public init(defaultTable: RouteTable, userTableURL: URL?, rules: [RouteRule] = [],
                completing: @escaping @Sendable (RouteTable) -> RouteTable = { $0 }) {
        self.completing = completing
        self.builtin = defaultTable
        self.userTableURL = userTableURL
        self.rules = rules
        self.lastValid = defaultTable
    }

    /// 现在生效的表
    public var current: RouteTable { lock.withLock { lastValid } }

    /// 重新读用户表并校验;失败保留上一份有效的表。启动时调一次就是初次加载。
    @discardableResult
    public func reload() -> RouteTableLoad {
        lock.withLock {
            lastSeen = FileFingerprint(userTableURL)
            return apply(userTableURL.flatMap { try? Data(contentsOf: $0) })
        }
    }

    /// 换 app 交来的规则(入口配置变了,ADR-0024 4.5 第 7 条「入口配置或路由表变了就重新校验」),
    /// 并按新规则重读用户表、重新校验——口径与 reload 相同:用户表合格就采用;不合格沿用上一份有效的表
    /// (它在旧规则下合格,新规则下未必,问题照报);用户表不存在就是默认表。
    /// 只换加载器里的表,装进 hub 由调用方做(`await hub.install(loader.current)`)。
    @discardableResult
    public func replaceRules(_ newRules: [RouteRule]) -> RouteTableLoad {
        lock.withLock {
            rules = newRules
            lastSeen = FileFingerprint(userTableURL)
            return apply(userTableURL.flatMap { try? Data(contentsOf: $0) })
        }
    }

    /// 默认表与规则一起换(app 认得的节点变了:运行中重新加载了干活 Agent),再按新规则重读用户表——口径同 replaceRules。
    /// 用户表不存在时现在生效的就是新的默认表
    @discardableResult
    public func replaceDefaults(table: RouteTable, rules newRules: [RouteRule]) -> RouteTableLoad {
        lock.withLock {
            builtin = table
            rules = newRules
            lastSeen = FileFingerprint(userTableURL)
            return apply(userTableURL.flatMap { try? Data(contentsOf: $0) })
        }
    }

    /// 监视用户表所在目录:文件被新建、替换(原子写)、删除或原地改写都会触发重载;
    /// 用户表的 mtime / inode / 大小都没变的事件(如同目录日志库的写入)忽略。回调在后台队列上。
    public func startWatching(onReload: @escaping @Sendable (RouteTableLoad) -> Void) {
        guard let url = userTableURL else { return }
        let watcher = DirectoryWatcher(file: url) { [weak self] in
            guard let self, let load = self.reloadIfChanged() else { return }
            onReload(load)
        }
        let old = lock.withLock { () -> DirectoryWatcher? in
            defer { self.watcher = watcher }
            return self.watcher
        }
        old?.stop() // 锁外停
        watcher.start()
    }

    /// 监视用户表,每次重载后把加载器此刻的当前表装进 hub:装的不是这次回调带来的那份——几次重载的 Task 乱序执行时
    /// 旧表不会后装覆盖新表;热重载读到坏表时当前表仍是改坏之前那份(不退回默认表)。`onReload` 在装表之前调。
    public func startWatching(installingInto hub: EventHub, onReload: @escaping @Sendable (RouteTableLoad) -> Void) {
        startWatching(onReload: installer(into: hub, schedule: { work in Task { await work() } }, onReload: onReload))
    }

    /// 重载回调:先报这次加载,再排一件装表的事——装表在那件事真正执行时才读 `current`,
    /// 几件装表的事乱序执行时,后执行的那件装的也是最新的表
    func installer(into hub: EventHub, schedule: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void,
                   onReload: @escaping @Sendable (RouteTableLoad) -> Void) -> @Sendable (RouteTableLoad) -> Void {
        { [weak self] load in
            onReload(load)
            schedule { [weak self] in
                guard let self else { return }
                await hub.install(current)
            }
        }
    }

    /// 用户表的文件名(提示里用)
    public var userTableName: String { userTableURL?.lastPathComponent ?? "routes.json" }

    public func stopWatching() {
        let old = lock.withLock { () -> DirectoryWatcher? in
            defer { watcher = nil }
            return watcher
        }
        old?.stop()
    }

    private func reloadIfChanged() -> RouteTableLoad? {
        lock.withLock {
            let fingerprint = FileFingerprint(userTableURL)
            guard fingerprint != lastSeen else { return nil }
            lastSeen = fingerprint
            return apply(userTableURL.flatMap { try? Data(contentsOf: $0) })
        }
    }

    /// 在锁内调用
    private func apply(_ content: Data?) -> RouteTableLoad {
        guard let content else {
            // 用户表不存在:用默认表(内建表有错也只能用它,问题照报)
            lastValid = builtin
            return RouteTableLoad(table: builtin, origin: .builtin,
                                  problems: RouteValidator.validate(builtin, rules: rules))
        }
        let name = userTableName
        let written: RouteTable
        do {
            written = try JSONDecoder().decode(RouteTable.self, from: content)
        } catch {
            return RouteTableLoad(table: lastValid, origin: .previous, problems: [
                .error("用户路由表 \(name) 读不出(\(Self.describe(error)))"),
            ])
        }
        let candidate = completing(written)
        let problems = RouteValidator.validate(candidate, rules: rules)
        guard !problems.contains(where: { $0.severity == .error }) else {
            // 「没采用、沿用上一份」由 origin == .previous 表达,提示文字由组装根按它拼
            return RouteTableLoad(table: lastValid, origin: .previous, problems: problems)
        }
        lastValid = candidate
        return RouteTableLoad(table: candidate, origin: .user, problems: problems, completed: candidate != written)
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

/// 用户表的指纹:存不存在、inode、大小、修改时刻;任一变了才去读内容
struct FileFingerprint: Equatable {
    let exists: Bool
    let inode: Int?
    let size: Int?
    let modified: Date?

    init(_ url: URL?) {
        let attributes = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        exists = attributes != nil
        inode = (attributes?[.systemFileNumber] as? NSNumber)?.intValue
        size = (attributes?[.size] as? NSNumber)?.intValue
        modified = attributes?[.modificationDate] as? Date
    }
}

/// 监视一个文件所在的目录(新建、改名替换、删除)和文件本身(原地改写),
/// 有动静就在短暂合并后回调一次。目录事件后重新挂上文件监视(文件可能被换成了新的 inode)。
/// 状态由自己的锁保护:stop 可在任意线程(含本队列)调用,不会自锁。
final class DirectoryWatcher: @unchecked Sendable {
    private let file: URL
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "vela.eventcore.routes-watch")
    private let lock = NSLock()
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var stopped = false
    private var pending = false

    init(file: URL, onChange: @escaping @Sendable () -> Void) {
        self.file = file
        self.onChange = onChange
    }

    deinit {
        directorySource?.cancel()
        fileSource?.cancel()
    }

    func start() {
        guard !lock.withLock({ stopped }) else { return }
        let directory = makeSource(path: file.deletingLastPathComponent().path, events: [.write, .rename, .delete])
        let rejected = lock.withLock { () -> DispatchSourceFileSystemObject? in
            guard !stopped else { return directory } // start 途中被停:新建的也不要
            directorySource = directory
            return nil
        }
        rejected?.cancel()
        attachFileSource()
    }

    func stop() {
        let sources = lock.withLock { () -> [DispatchSourceFileSystemObject?] in
            stopped = true
            defer { directorySource = nil; fileSource = nil }
            return [directorySource, fileSource]
        }
        sources.forEach { $0?.cancel() } // 取消处理器里关 fd
    }

    private func attachFileSource() {
        let fresh = makeSource(path: file.path, events: [.write, .extend, .rename, .delete])
        let old = lock.withLock { () -> DispatchSourceFileSystemObject? in
            guard !stopped else { return fresh } // 已停:新挂的这个也不要
            defer { fileSource = fresh }
            return fileSource
        }
        old?.cancel()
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
        let first = lock.withLock { () -> Bool in
            guard !stopped, !pending else { return false }
            pending = true
            return true
        }
        guard first else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self else { return }
            let live = self.lock.withLock { () -> Bool in
                self.pending = false
                return !self.stopped
            }
            guard live else { return }
            self.attachFileSource()
            // 挂文件监视期间可能被停:回调前再确认一次,停止后不再回调
            guard !self.lock.withLock({ self.stopped }) else { return }
            self.onChange()
        }
    }
}

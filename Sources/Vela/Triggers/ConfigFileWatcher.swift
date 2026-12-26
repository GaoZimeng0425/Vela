import Foundation

/// 配置文件的指纹:存不存在、inode、大小、修改时刻、状态改变时刻(纳秒;chmod、chown 改的是后者);任一变了才算真变了。
/// 同目录的日志库、定时状态写盘只会让目录有动静,这两个文件的指纹不变,不触发重读
struct ConfigFileFingerprint: Equatable, Sendable {
    let exists: Bool
    let inode: UInt64
    let size: Int64
    let modified: timespec
    let changed: timespec

    init(_ url: URL?) {
        var info = stat()
        // 跟随符号链接:dotfiles 链过来的配置,改的是目标
        guard let url, stat(url.path, &info) == 0 else {
            exists = false
            inode = 0
            size = 0
            modified = timespec()
            changed = timespec()
            return
        }
        exists = true
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.exists == rhs.exists && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

/// 监视同一目录下的几个配置文件:目录有新建、改名替换、删除,或文件本身被原地改写、改了权限,短暂合并后回调一次。
/// 只报「有动静」,真变没变由调用方按指纹判断(`TriggerRouteReloader.reloadIfChanged`)。
/// 目录事件后重新挂上文件监视(原子写换成了新的 inode)。回调在自己的后台队列上;stop 可在任意线程调用。
/// 思路同 EventCore 的 DirectoryWatcher(那个只看一个文件、不公开;8e 定为在这里另写,不公开它)
final class ConfigFileWatcher: @unchecked Sendable {
    private let directory: URL
    /// 每次目录有动静后现取:盯整个目录的那种,文件会多会少
    private let files: @Sendable () -> [URL]
    private let onChange: @Sendable () -> Void
    /// 合并窗口;时钟可注入(测试用更长的窗口,等待交由 TestWaits 带上限地等)
    private let debounce: DispatchTimeInterval
    private let queue = DispatchQueue(label: "vela.triggers.watch")
    private let lock = NSLock()
    // 以下由 lock 保护
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSources: [DispatchSourceFileSystemObject] = []
    private var stopped = false
    private var pending = false

    /// files 须在同一目录下
    convenience init(files: [URL], debounce: Duration = .milliseconds(50), onChange: @escaping @Sendable () -> Void) {
        self.init(directory: files.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/"),
                  files: { files }, debounce: debounce, onChange: onChange)
    }

    /// 盯一个目录和里面全部的 .json(一个文件一份配置的那种)
    convenience init(directory: URL, debounce: Duration, onChange: @escaping @Sendable () -> Void) {
        self.init(directory: directory, files: {
            let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return (files ?? []).filter { $0.pathExtension.lowercased() == "json" }
        }, debounce: debounce, onChange: onChange)
    }

    private init(directory: URL, files: @escaping @Sendable () -> [URL], debounce: Duration, onChange: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.files = files
        self.onChange = onChange
        self.debounce = Self.interval(debounce)
    }

    private static func interval(_ duration: Duration) -> DispatchTimeInterval {
        let components = duration.components
        return .nanoseconds(Int(components.seconds) &* 1_000_000_000 &+ Int(components.attoseconds / 1_000_000_000))
    }

    deinit {
        directorySource?.cancel()
        fileSources.forEach { $0.cancel() }
    }

    func start() {
        let source = makeSource(path: directory.path, events: [.write, .rename, .delete])
        let rejected = lock.withLock { () -> DispatchSourceFileSystemObject? in
            guard !stopped else { return source }
            directorySource = source
            return nil
        }
        rejected?.cancel()
        attachFileSources()
    }

    func stop() {
        let sources = lock.withLock { () -> [DispatchSourceFileSystemObject] in
            stopped = true
            defer {
                directorySource = nil
                fileSources = []
            }
            return [directorySource].compactMap { $0 } + fileSources
        }
        sources.forEach { $0.cancel() } // 取消处理器里关 fd
    }

    private func attachFileSources() {
        let fresh = files().compactMap { makeSource(path: $0.path, events: [.write, .extend, .attrib, .rename, .delete]) }
        let old = lock.withLock { () -> [DispatchSourceFileSystemObject] in
            guard !stopped else { return fresh } // 已停:新挂的也不要
            defer { fileSources = fresh }
            return fileSources
        }
        old.forEach { $0.cancel() }
    }

    private func makeSource(path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY | O_NONBLOCK) // 路径上要是个管道,open 不挂住
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in self?.changed() }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// 在 queue 上调用:合并去抖窗口里的连串事件(原子写是「建临时文件 + 改名」两下)
    private func changed() {
        let first = lock.withLock { () -> Bool in
            guard !stopped, !pending else { return false }
            pending = true
            return true
        }
        guard first else { return }
        queue.asyncAfter(deadline: .now() + debounce) { [weak self] in
            guard let self else { return }
            let live = self.lock.withLock { () -> Bool in
                self.pending = false
                return !self.stopped
            }
            guard live else { return }
            self.attachFileSources()
            guard !self.lock.withLock({ self.stopped }) else { return }
            self.onChange()
        }
    }
}

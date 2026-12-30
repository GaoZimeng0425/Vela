import Darwin
import Foundation

// JSONL 持久化后端:对应 DSH session-persistence-jsonl/src/index.ts 的 JsonlSessionPersistence
// 与 JsonlBackendTracker(storage.ts:382-640),compression 固定 'none',布局收成扁平的
// `<root>/<id>.jsonl`(ADR-0033 5.4:一场会话一个文件;DSH 的 projectDir/sessionDir 层级、
// 世代文件与迁移机制只服务多格式版本共存,见 generation.ts:1-8,不搬)。
// 会话懒物化(index.ts:347-352):created 之刻起本进程立即可见,第一次 append 或 flush 才到
// 磁盘;崩溃前从未物化的会话等于从未存在。
// 单写者两道闸:进程内的写者登记(tracker,storage.ts:390-560)+ 跨进程的 flock 租约
// (SessionWriteLease)。写 open 先原子认领进程内席位,再拿内核锁;created 的句柄在第一条
// 日志字节发布之前才拿锁——未物化的会话不留任何文件系统足迹(index.ts:506-510)。
// 不搬:zstd 压缩与全部解码器、win32.ts、迁移验证与目录迁移、coldLogMemo(冷读与紧随其后的
// resume 之间复用一次解析结果的交接缓存,index.ts:81-86,是优化不是合同)、listing 限流器
// (并发列目录的并发上限,Swift 侧顺序扫描)。

/// 活跃事件写 behind 批窗口的最长有意等待(storage.ts:38):首条待写事件开启固定窗口,
/// 后来的事件加入但不重置截止时间。
public let LIVE_WRITE_BATCH_MAX_DELAY_MS: Int64 = 200

// MARK: - 调度与选项

/// 写 behind 窗口的调度口(storage.ts:282-286 的 setTimeout 对应物):「等多久」由窗口时长定,
/// 「怎么等」可注入——测试用虚拟调度器手动触发,不真等 200 毫秒。
public protocol SessionWriteWindowScheduler: Sendable {
    /// 在 delay 毫秒后执行 fire。同一时刻至多一个窗口在等(排队由调用方保证)。
    func schedule(afterMilliseconds delay: Int64, _ fire: @escaping @Sendable () async -> Void)
}

/// 缺省调度:真等指定毫秒。等待任务被取消就不触发(等价 clearTimeout 之后的静默)。
public struct TaskSleepWindowScheduler: SessionWriteWindowScheduler {
    public init() {}

    public func schedule(afterMilliseconds delay: Int64, _ fire: @escaping @Sendable () async -> Void) {
        Task.detached(priority: nil) {
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            await fire()
        }
    }
}

/// JSONL 后端的构造选项。窗口时长与调度器可注入(任务约定:测试不真等 200 毫秒);
/// 批追加原语可注入(测试制造部分写失败,验证回滚截断)。其余一切是调度细节,不是部署配置。
public struct JSONLSessionPersistenceOptions: Sendable {
    public init() {}

    /// 写 behind 批窗口的时长(毫秒);缺省 200(storage.ts:38)。
    public var liveWriteBatchMaxDelayMilliseconds: Int64 = LIVE_WRITE_BATCH_MAX_DELAY_MS
    /// 窗口到期怎么等;缺省真等。
    public var windowScheduler: any SessionWriteWindowScheduler = TaskSleepWindowScheduler()
    /// 一批追加字节的落盘原语(nil 用真实 POSIX 追加:O_APPEND 写全量 + fsync)。
    /// 注入方负责失败时留下部分字节,后端在其外层做回滚截断。
    public var batchAppender: (@Sendable (_ path: String, _ content: Data) async throws -> Void)?
    /// 警告的去处(名字与投影缓存那边一致):截撕裂尾之类的可恢复事件报在这里,
    /// 对应 DSH 的 logger.warn(index.ts:1191)。nil 时吞掉。
    public var warningHandler: (@Sendable (String) -> Void)?
    /// 写得慢的报告(ADR-0024 4.7 第 8 条的「计时」):一批事件从进缓冲到落盘超过阈值时报一行;缺省只带钟、不报。
    public var writeTiming = SessionWriteTiming()
    /// 落盘前对自由文本字段的抹除器(nil 原样):装配根把 `SecretRedactor.redact` 接进来(ADR-0033 第 12 节)。
    /// 只改写进文件的字节,内存里的事件不动;对不含密钥的文本是恒等,同一批事件接与不接读回的内容逐字相同
    public var textRedactor: (@Sendable (String) -> String)?
}

// MARK: - 文件身份与修订

/// 一次 stat 读到的文件身份(generation.ts:162-170 的 JsonlPhysicalIdentity):
/// 修订令牌与稳定读都靠它。
struct FileIdentity: Equatable, Sendable {
    let dev: UInt64
    let ino: UInt64
    let size: UInt64
    let mtimeNs: Int64
    let ctimeNs: Int64

    /// 由文件元数据派生的尽力而为修订令牌(index.ts:225-234):dev、ino、size、mtime、ctime。
    var revisionToken: String { "\(dev):\(ino):\(size):\(mtimeNs):\(ctimeNs)" }
}

// MARK: - POSIX 原语

/// POSIX 调用失败的错误:带 errno,调用方按码分流(ENOENT = 不存在,EEXIST = 已在,
/// EAGAIN/EWOULDBLOCK = 锁被占)。
struct POSIXError: Error, Sendable, CustomStringConvertible {
    let errno: Int32
    let context: String

    var isENOENT: Bool { errno == ENOENT }
    var isContention: Bool { errno == EAGAIN || errno == EWOULDBLOCK }

    var description: String { "\(context): \(String(cString: strerror(errno))) (errno \(errno))" }
}

/// 后端用到的系统调用薄封装。每个失败都带着现场与 errno 抛出;除注明「尽力而为」处,错误一律上抛。
enum Posix {
    private static func validate(_ result: Int32, _ context: String) throws {
        if result == -1 {
            throw POSIXError(errno: Darwin.errno, context: context)
        }
    }

    /// read/write 的返回是 ssize_t(Int):-1 才是失败。
    private static func validate(_ result: Int, _ context: String) throws {
        if result == -1 {
            throw POSIXError(errno: Darwin.errno, context: context)
        }
    }

    /// 排他写打开(O_WRONLY | O_CREAT | O_EXCL,0600):实体化的临时文件用。
    static func openExclusiveWrite(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        try validate(fd, "open(\(path), O_WRONLY|O_CREAT|O_EXCL)")
        return fd
    }

    static func openAppend(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_WRONLY | O_APPEND)
        try validate(fd, "open(\(path), O_WRONLY|O_APPEND)")
        return fd
    }

    static func openRead(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_RDONLY)
        try validate(fd, "open(\(path), O_RDONLY)")
        return fd
    }

    static func openReadWrite(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_RDWR)
        try validate(fd, "open(\(path), O_RDWR)")
        return fd
    }

    /// 关描述符;尽力而为:关不掉不改变已完成的写入(defer 场景用)。
    static func closeFD(_ fd: Int32) {
        _ = Darwin.close(fd)
    }

    /// 关描述符并传播 close(2) 的失败:lease 的释放路径用这个,释放失败要与原错误并报
    /// (DSH 的 release 会抛,lease.ts:102-112)。
    static func closeFDThrowing(_ fd: Int32) throws {
        try validate(Darwin.close(fd), "close(fd \(fd))")
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var cursor = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let sent = Darwin.write(fd, cursor, remaining)
                try validate(sent, "write(\(remaining) bytes)")
                cursor = cursor.advanced(by: sent)
                remaining -= sent
            }
        }
    }

    static func fsyncFD(_ fd: Int32) throws {
        try validate(Darwin.fsync(fd), "fsync(fd \(fd))")
    }

    static func fileSize(atPath path: String) throws -> Int64 {
        // 经 fstat 而不是 stat(2):C 的函数 `stat` 与结构体 `stat` 同名,Swift 调用位会被
        // 结构体遮住;open + fstat 绕开这处遮蔽。
        let fd = try openRead(path)
        defer { closeFD(fd) }
        var st = stat()
        try validate(Darwin.fstat(fd, &st), "fstat(\(path))")
        return st.st_size
    }

    static func statIdentity(_ path: String) throws -> FileIdentity {
        let fd = try openRead(path)
        defer { closeFD(fd) }
        return try fstatIdentity(fd)
    }

    static func fstatIdentity(_ fd: Int32) throws -> FileIdentity {
        var st = stat()
        try validate(Darwin.fstat(fd, &st), "fstat(fd \(fd))")
        return identity(of: st)
    }

    private static func identity(of st: stat) -> FileIdentity {
        FileIdentity(
            dev: UInt64(st.st_dev),
            ino: UInt64(st.st_ino),
            size: UInt64(max(0, st.st_size)),
            mtimeNs: timespecNs(st.st_mtimespec),
            ctimeNs: timespecNs(st.st_ctimespec))
    }

    private static func timespecNs(_ ts: timespec) -> Int64 {
        Int64(ts.tv_sec) * 1_000_000_000 + Int64(ts.tv_nsec)
    }

    static func ftruncateFD(_ fd: Int32, _ offset: Int64) throws {
        try validate(Darwin.ftruncate(fd, offset), "ftruncate(fd \(fd), \(offset))")
    }

    static func truncateFile(_ path: String, _ offset: Int64) throws {
        try validate(Darwin.truncate(path, offset), "truncate(\(path), \(offset))")
    }

    static func link(_ existing: String, _ target: String) throws {
        try validate(Darwin.link(existing, target), "link(\(existing) -> \(target))")
    }

    static func unlink(_ path: String) throws {
        try validate(Darwin.unlink(path), "unlink(\(path))")
    }

    /// 递归建目录,0700;已存在不算失败。Cocoa 错误原样上抛(此处的调用方不做 ENOENT 分流)。
    static func mkdirP(_ path: String, _ mode: mode_t) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(mode)])
    }

    /// fsync 一个 POSIX 目录,新建的目录项才崩溃持久(index.ts:1671-1681)。
    static func syncDir(_ path: String) throws {
        let fd = Darwin.open(path, O_RDONLY)
        try validate(fd, "open(\(path), O_RDONLY) for fsync")
        defer { closeFD(fd) }
        try fsyncFD(fd)
    }

    static func readFile(_ path: String) throws -> Data {
        let fd = try openRead(path)
        defer { closeFD(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let received = Darwin.read(fd, &buffer, buffer.count)
            try validate(received, "read(\(path))")
            if received == 0 { return data }
            data.append(contentsOf: buffer[0..<received])
        }
    }

    /// 读文件的第一行,有界分块(index.ts:1742-1771):大日志只花头一行读的代价。
    /// 空文件或没有完整首行返回 nil。
    static func readFirstLine(_ path: String) throws -> String? {
        let fd = try openRead(path)
        defer { closeFD(fd) }
        var chunks: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let received = Darwin.read(fd, &buffer, buffer.count)
            try validate(received, "read(\(path))")
            if received == 0 { return nil }
            if let newline = buffer[0..<received].firstIndex(of: 0x0A) {
                chunks.append(contentsOf: buffer[0..<newline])
                return String(decoding: chunks, as: UTF8.self)
            }
            chunks.append(contentsOf: buffer[0..<received])
        }
    }

    /// 追加一批字节并 fsync(index.ts:1688-1716 的写入半边):open O_APPEND → 写全量 → fsync。
    static func appendDurable(_ path: String, _ content: Data) throws {
        let fd = try openAppend(path)
        defer { closeFD(fd) }
        try writeAll(fd, content)
        try fsyncFD(fd)
    }

    /// 回滚截断到旧长度并 fsync(index.ts:1718-1726):不变的光标会重试这一批,
    /// 留下部分字节会产生重复的序号。
    static func rollbackAppend(_ path: String, to size: Int64) throws {
        let fd = try openReadWrite(path)
        defer { closeFD(fd) }
        try ftruncateFD(fd, size)
        try fsyncFD(fd)
    }

    /// 截断日志文件到 offset 字节并 fsync(丢弃崩溃尾,index.ts:1728-1738)。
    static func repair(_ path: String, to offset: Int64) throws {
        try truncateFile(path, offset)
        let fd = try openReadWrite(path)
        defer { closeFD(fd) }
        try fsyncFD(fd)
    }

    static func flockExclusive(_ fd: Int32) throws {
        // C 的函数 `flock` 与 fcntl 的结构体 `flock` 同名;调用位带两个 Int32 实参,
        // 重载决议会选到函数那一侧(结构体的逐成员构造吃不下这对实参)。
        try validate(flock(fd, LOCK_EX | LOCK_NB), "flock(fd \(fd), LOCK_EX|LOCK_NB)")
    }

    /// 真实路径;解不出来(含 ENOENT)返回 nil。
    static func realpath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.realpath(path, &buffer) != nil else { return nil }
        // CChar 是 Int8,收成 UTF8 字节再转字符串,截掉终止零。
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func dirname(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    /// 随机十六进制令牌,临时文件名用(index.ts:1636-1637)。
    static func randomHexToken(_ byteCount: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &rng) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 跨进程写租约

/// 跨进程写所有权锁(lease.ts 的对应物):会话文件旁边的内核锁文件 `<id>.jsonl.lock`,
/// POSIX 用非阻塞 flock(2)。争用映射成 `SessionAlreadyOwnedError`;内核在持有者的描述符
/// 关闭时释放锁(含任何进程死亡),崩溃的持有者绝不挡后来者。刻意没有过期机制:活着的卡死
/// 持有者保留锁直到进程退出——过期会抢走一个停滞写者,它恢复后的追加会把日志撕开(lease.ts:2-4)。
/// POSIX 锁认 inode 不认路径:锁住后核对被锁的 inode 还是锁路径上的那个文件,否则重试
/// (lease.ts:66-92)——被解链重建的锁文件带着新 inode,锁在孤儿 inode 上证明不了什么。
/// 锁文件永不删除:每个锁属于已物化或物化中的会话,留下文件保住后来者核对的稳定 inode
/// (lease.ts:3-4)。读者从不碰锁。
/// DSH 把锁放进会话目录里的 `session.lock`;Vela 的扁平布局没有会话目录,锁文件用
/// `<id>.jsonl.lock`——它不以 `.jsonl` 结尾,不会被 list 当成会话。
final class SessionWriteLease: Sendable {
    private let fd: Int32
    private let stateLock = NSLock()
    private nonisolated(unsafe) var released = false

    static func lockPath(root: String, id: SessionId) -> String {
        "\(root)/\(id).jsonl.lock"
    }

    /// 拿会话的内核写锁(lease.ts:48-94)。
    /// - Throws: 争用与其他进程持锁时抛 `SessionAlreadyOwnedError`。
    static func acquire(root: String, id: SessionId) throws -> SessionWriteLease {
        // 锁可能先建出根目录,目录权限与实体化一致(lease.ts:49-52)。
        try Posix.mkdirP(root, 0o700)
        let path = lockPath(root: root, id: id)
        // 有界重试:锁一个刚被释放的创建者解链的 inode 时重新开新文件;稳态只要一轮。
        for _ in 0..<3 {
            let fd = try Posix.openLockFile(path)
            do {
                do {
                    try Posix.flockExclusive(fd)
                } catch let error as POSIXError where error.isContention {
                    throw SessionPersistenceError.alreadyOwned(sessionId: id)
                }
                let held = try Posix.fstatIdentity(fd)
                let current: FileIdentity?
                do { current = try Posix.statIdentity(path) } catch let error as POSIXError where error.isENOENT { current = nil }
                if let current, current.dev == held.dev, current.ino == held.ino {
                    return SessionWriteLease(fd: fd)
                }
            } catch {
                Posix.closeFD(fd)
                throw error
            }
            // 锁住的 inode 已不是锁路径上的那个文件:对着现在站在那里的重来。
            Posix.closeFD(fd)
        }
        throw SessionPersistenceError.alreadyOwned(sessionId: id)
    }

    private init(fd: Int32) {
        self.fd = fd
    }

    /// 关描述符释放内核锁。幂等;锁文件不删(见类注释)。
    func release() throws {
        stateLock.lock()
        if released {
            stateLock.unlock()
            return
        }
        released = true
        stateLock.unlock()
        // 释放失败要能让调用方看见(与 open 失败并报);锁文件不删(见类注释)。
        try Posix.closeFDThrowing(fd)
    }
}

private extension Posix {
    /// 锁文件的打开:O_WRONLY | O_CREAT,0600。不 O_TRUNC:内容从不被读,截断没有意义。
    static func openLockFile(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT, 0o600)
        try validate(fd, "open(\(path), O_WRONLY|O_CREAT)")
        return fd
    }
}

// MARK: - 后端

/// 一份解析、校验过的已存储日志(index.ts:143-152 的 StoredLogBase):正文读与写 open 共用。
/// 撕裂尾不进 events,`tornTruncateTo` 记下它的起点,写路径在第一次新追加前截掉。
struct StoredLog: Sendable {
    let header: SessionHeader
    let inheritedEventCount: SessionLogOffset
    let events: [SessionEvent]
    let tornTruncateTo: Int?
    let revision: SessionPersistenceRevision
}

/// JSONL 会话持久化。每场会话一个文件 `<root>/<id>.jsonl`:首行会话头,之后每事件一行。
/// 语义见 `SessionPersistence` 的契约注释;物化与追加的文件机制:
/// - 实体化:临时文件写好、fsync、用 `link()` 发布——不用 `rename()`,link 对已存在的终点抛
///   EEXIST,两个进程并发实体化同一个 id 不可能互相覆盖;再 fsync 父目录,新目录项才崩溃持久
///   (index.ts:1559-1599)。
/// - 追加:O_APPEND 写全量加 fsync;部分写或 sync 失败先回滚截断到旧长度再抛——不变的光标会
///   重试这一批,留下部分字节会产生重复的序号(index.ts:1683-1726)。
/// - 撕裂尾:第一次新追加之前持久截掉(index.ts:1183-1192)。
public final class JSONLSessionPersistence: SessionPersistence, @unchecked Sendable {
    /// 后端标签:进内存修订令牌与聚合错误文本(storage.ts:406)。
    static let backendName = "session-persistence-jsonl"

    /// 进程内的写者席位(storage.ts:390-560):`constructing` 是正在构造句柄的认领。
    enum WriterSlot {
        case constructing
        case handle(JSONLSessionHandle)
    }

    /// 本进程登记的已创建未物化会话(storage.ts:382-388):它让 created 的会话在实体化之前
    /// 就能被 `stat`/`list`/`open` 看到。
    struct PendingSession: Sendable {
        let header: SessionHeader
        let revision: SessionPersistenceRevision
        let inheritedEventCount: SessionLogOffset
    }

    private let root: String
    private let options: JSONLSessionPersistenceOptions
    private let stateLock = NSLock()
    private nonisolated(unsafe) var writers: [SessionId: WriterSlot] = [:]
    private nonisolated(unsafe) var pending: [SessionId: PendingSession] = [:]
    private nonisolated(unsafe) var revisionCounter = 0

    /// - Parameters:
    ///   - root: 全部会话文件的根目录。必给、没有缺省:缺省 cwd 会随着进程的 cwd 变化把会话
    ///     文件撒得到处都是(index.ts:113-121)。已存在的根必须是可读目录;不存在的根在第一次
    ///     实体化时创建。
    ///   - options: 写 behind 窗口与可注入的调度、落盘原语。
    public init(root: URL, options: JSONLSessionPersistenceOptions = JSONLSessionPersistenceOptions()) throws {
        // 解析一次,之后进程 cwd 的变化不会把一个后端劈成两个根(index.ts:409-410)。
        self.root = root.standardizedFileURL.path
        self.options = options
        try assertUsableRoot()
    }

    /// 已配置的根必须已是可读目录(index.ts:1856-1864);不存在留给第一次实体化。
    private func assertUsableRoot() throws {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: root)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return }
            throw error
        }
    }

    /// 扁平布局直接把 id 当文件名,不能安全当文件名的 id 当场拒(DSH 用 encodeSegment 逐字转义,
    /// format.ts:202-217;Vela 不改写文件名)。空、`.`、`..`、含 `/` 或 NUL 的都拒。
    private func assertUsableFileId(_ id: SessionId) throws {
        if id.isEmpty || id == "." || id == ".." || id.contains("/") || id.contains("\0") {
            throw SessionPersistenceError.invalidSessionId(id)
        }
    }

    private func logPath(_ id: SessionId) -> String {
        "\(root)/\(id).jsonl"
    }

    private func lockPath(_ id: SessionId) -> String {
        SessionWriteLease.lockPath(root: root, id: id)
    }

    /// 一场会话的日志文件在不在磁盘上:在,给出路径;不在,返回 nil。只有 ENOENT 算不存在,
    /// 其余 I/O 失败必须浮出来(index.ts:2065-2086 的 exists)。调用方先过 assertUsableFileId。
    private func findLog(_ id: SessionId) throws -> String? {
        let path = logPath(id)
        do {
            _ = try Posix.statIdentity(path)
            return path
        } catch let error as POSIXError where error.isENOENT {
            return nil
        }
    }

    // MARK: - SessionPersistence

    public func create(header: SessionHeader, inheritedEventCount: SessionLogOffset?) async throws -> any SessionHandle {
        // 头的快败校验(materializeCreateHeader,storage-contract.ts:141-150):createdAt 必须是
        // 非负整数。Swift 的值类型天然满足「检查过的值就是要存储的值」,不再深快照。
        if header.createdAt < 0 {
            throw SessionPersistenceError.corruption("session metadata createdAt must be a non-negative safe integer")
        }
        // 头行编码会在物化时强制的规矩,create 时先快败(index.ts:493-495):
        // seeded 必须带精确继承数,unseeded 必须为 0 或缺省(format.ts:124-130)。
        if header.isSeeded && inheritedEventCount == nil {
            throw SessionPersistenceError.corruption("seeded session header requires an inherited event count")
        }
        if !header.isSeeded && (inheritedEventCount?.value ?? 0) != 0 {
            throw SessionPersistenceError.corruption("unseeded session header inherited event count must be 0")
        }
        let sessionId = header.id
        try assertUsableFileId(sessionId)
        let inherited = try SessionLogOffset(inheritedEventCount?.value ?? 0)
        // 原子认领:检查与登记在同一个临界区里,锁内复查(storage.ts:421-439 的 registerCreated)。
        // 两个并发 create 同一个 id,只有先占上席位的那次往下走,后来者当场 alreadyExists;
        // 认领与磁盘检查之间不再有缝。实体化之前这份登记是唯一的守卫:会话 id 不跨进程碰撞,
        // 磁盘上也没有可供另一进程打开的产物;句柄在第一次物化写时拿跨进程锁
        // (storage.ts:413-417 的规矩)。
        let entry: PendingSession = try stateLock.withLock {
            if writers[sessionId] != nil || pending[sessionId] != nil {
                throw SessionPersistenceError.alreadyExists(sessionId: sessionId)
            }
            revisionCounter += 1
            let revision = SessionPersistenceRevision("memory:\(Self.backendName):\(revisionCounter)")
            let entry = PendingSession(header: header, revision: revision, inheritedEventCount: inherited)
            pending[sessionId] = entry
            writers[sessionId] = .constructing
            return entry
        }
        do {
            // 磁盘检查在认领之后:撞上已存在的日志同样按占用拒(index.ts:503-505),
            // 认领在回滚里放掉。
            if try findLog(sessionId) != nil {
                throw SessionPersistenceError.alreadyExists(sessionId: sessionId)
            }
        } catch {
            stateLock.withLock {
                pending.removeValue(forKey: sessionId)
                if case .constructing? = writers[sessionId] { writers.removeValue(forKey: sessionId) }
            }
            throw error
        }
        let handle = JSONLSessionHandle(
            backend: self, id: sessionId, header: header, access: .write,
            cursor: 0, materialized: false, inheritedEventCount: entry.inheritedEventCount,
            windowMilliseconds: options.liveWriteBatchMaxDelayMilliseconds,
            windowScheduler: options.windowScheduler,
            writeTiming: options.writeTiming)
        // 句柄就绪:当前席位还是自己那条 .constructing 才上岗。
        let adopted = stateLock.withLock { () -> Bool in
            if case .constructing? = writers[sessionId] {
                writers[sessionId] = .handle(handle)
                return true
            }
            return false
        }
        if !adopted {
            // 防御(原子认领下不应发生):席位已归别家——不动它的登记,自己的这条句柄从未
            // 登记过、也没拿过租约,直接按占用拒。
            throw SessionPersistenceError.alreadyExists(sessionId: sessionId)
        }
        return handle
    }

    public func open(_ id: SessionId, access: SessionAccess) async throws -> any SessionHandle {
        try assertUsableFileId(id)
        if access == .read {
            // 等在途的写关闭完成再读(index.ts:563、809):读到最后一次排空后的状态。
            if case .handle(let writer)? = stateLock.withLock({ writers[id] }), let task = writer.closeCompletion {
                try await task.value
            }
            if let entry = stateLock.withLock({ pending[id] }) {
                return JSONLSessionHandle(
                    backend: self, id: id, header: entry.header, access: .read,
                    cursor: 0, materialized: false, inheritedEventCount: entry.inheritedEventCount,
                    windowMilliseconds: options.liveWriteBatchMaxDelayMilliseconds,
                    windowScheduler: options.windowScheduler,
                    writeTiming: options.writeTiming)
            }
            guard let path = try findLog(id) else {
                throw SessionPersistenceError.notFound(sessionId: id)
            }
            let stored = try readStoredLog(path: path, expectedId: id)
            return JSONLSessionHandle(
                backend: self, id: id, header: stored.header, access: .read,
                cursor: 0, materialized: true, inheritedEventCount: stored.inheritedEventCount,
                windowMilliseconds: options.liveWriteBatchMaxDelayMilliseconds,
                windowScheduler: options.windowScheduler,
                writeTiming: options.writeTiming)
        }
        // 写:先原子认领进程内席位(storage.ts:431-439);此后无论怎么失败都回滚认领,
        // 保留原始诊断(index.ts:634-656)。
        try stateLock.withLock {
            if writers[id] != nil {
                throw SessionPersistenceError.alreadyOwned(sessionId: id)
            }
            writers[id] = .constructing
        }
        do {
            guard let path = try findLog(id) else {
                throw SessionPersistenceError.notFound(sessionId: id)
            }
            let lease = try SessionWriteLease.acquire(root: root, id: id)
            do {
                let stored = try readStoredLog(path: path, expectedId: id)
                let handle = JSONLSessionHandle(
                    backend: self, id: id, header: stored.header, access: .write,
                    cursor: stored.events.count, materialized: true,
                    inheritedEventCount: stored.inheritedEventCount,
                    tornTruncateTo: stored.tornTruncateTo,
                    recoveredTail: [],
                    primed: stored.events,
                    lease: lease,
                    windowMilliseconds: options.liveWriteBatchMaxDelayMilliseconds,
                    windowScheduler: options.windowScheduler,
                    writeTiming: options.writeTiming)
                // 句柄就绪:当前席位还是自己这条认领才上岗;不再属于自己时不动别人的席位,
                // 放开自己的租约后按占用拒(防御,原子认领下不应发生)。
                let adopted = stateLock.withLock { () -> Bool in
                    if case .constructing? = writers[id] {
                        writers[id] = .handle(handle)
                        return true
                    }
                    return false
                }
                if !adopted {
                    try? lease.release()
                    throw SessionPersistenceError.alreadyOwned(sessionId: id)
                }
                return handle
            } catch {
                // 释放失败与原错误并报,不吞(index.ts:640-653);认领在外层回滚。
                do {
                    try lease.release()
                } catch let releaseFailure {
                    throw SessionAggregateError(
                        message: "session \"\(id)\": write open failed and its lock release failed",
                        errors: [error, releaseFailure])
                }
                throw error
            }
        } catch {
            stateLock.withLock {
                if case .constructing = writers[id] { writers.removeValue(forKey: id) }
            }
            throw error
        }
    }

    /// 一个持久化屏障排空本实例的全部活跃写句柄(storage.ts:562-583):每个句柄路由的活跃事件
    /// 持久排空、各自物化;并发关闭的句柄算已 flush(close 自己排空过);其余失败聚合上报,
    /// 剩下的句柄照常 flush。
    public func flush() async throws {
        let handles = stateLock.withLock {
            writers.values.compactMap { slot -> JSONLSessionHandle? in
                if case .handle(let handle) = slot { return handle }
                return nil
            }
        }
        var failures: [Error] = []
        for handle in handles {
            do {
                try await handle.drainLive()
                try await handle.flush()
            } catch {
                if let persistenceError = error as? SessionPersistenceError,
                   case .handleClosed = persistenceError { continue }
                failures.append(error)
            }
        }
        if !failures.isEmpty {
            throw SessionAggregateError(message: "\(Self.backendName) flush failed", errors: failures)
        }
    }

    public func stat(_ id: SessionId) async throws -> SessionPersistenceSnapshot? {
        try assertUsableFileId(id)
        // 未物化的 pending 会话:头加内存修订令牌,没有物理产物可报(index.ts:681-684)。
        if let entry = stateLock.withLock({ pending[id] }) {
            return SessionPersistenceSnapshot(header: entry.header, revision: entry.revision)
        }
        guard let path = try findLog(id) else { return nil }
        let identity: FileIdentity
        do {
            identity = try Posix.statIdentity(path)
        } catch let error as POSIXError where error.isENOENT {
            return nil
        }
        guard let header = try readHeaderRecord(path: path, expectedId: id) else { return nil }
        return SessionPersistenceSnapshot(
            header: header,
            revision: SessionPersistenceRevision(identity.revisionToken),
            sizeBytes: Int(identity.size),
            location: SessionLocation(kind: "jsonl", path: path))
    }

    public func list() async throws -> [SessionPersistenceSnapshot] {
        // 先快照 pending 再扫盘(index.ts:717-720):首次追加落在扫描中途的会话仍在快照里,
        // create 到 list 的可见性没有洞。
        let pendingEntries = stateLock.withLock { Array(pending) }
        var snapshots: [SessionPersistenceSnapshot] = []
        var listed = Set<SessionId>()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: root)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                names = []
            } else {
                throw error
            }
        }
        for name in names where name.hasSuffix(".jsonl") {
            let path = "\(root)/\(name)"
            let identity: FileIdentity
            do {
                identity = try Posix.statIdentity(path)
            } catch let error as POSIXError where error.isENOENT {
                continue
            }
            // 不可读为一场会话的产物跳过,不fail整个列表(index.ts:1432-1445 的 readListedHeader)。
            let header: SessionHeader?
            do {
                header = try readHeaderRecord(path: path, expectedId: nil)
            } catch {
                if error is SessionPersistenceError { continue }
                throw error
            }
            guard let header else { continue }
            listed.insert(header.id)
            snapshots.append(SessionPersistenceSnapshot(
                header: header,
                revision: SessionPersistenceRevision(identity.revisionToken),
                sizeBytes: Int(identity.size),
                location: SessionLocation(kind: "jsonl", path: path)))
        }
        for (id, entry) in pendingEntries where !listed.contains(id) {
            snapshots.append(SessionPersistenceSnapshot(header: entry.header, revision: entry.revision))
        }
        return snapshots
    }

    // MARK: - 句柄面后的存储内部

    /// 解析一场会话的当前日志路径;扁平布局下就是那一个文件,不存在返回 nil。
    /// (DSH 在这里拒绝未来版本,index.ts:1132-1144;本实现的版本门在读正文时落,
    /// 对 read 的最终效果相同。)
    func resolveCurrentLog(_ id: SessionId) throws -> String? {
        try findLog(id)
    }

    /// 本进程是否还登记着一场已创建未物化的会话(storage.ts:476-482)。
    func hasPendingSession(_ id: SessionId) -> Bool {
        stateLock.withLock { pending[id] != nil }
    }

    /// 读、解析、校验一份已存储日志(index.ts:1043-1114 的 'none' 路,不带 coldLogMemo):
    /// 解析失败按损坏包一句上下文;格式拒绝补上原始日志路径(还没带时);身份与词表在解码之后查。
    /// 撕裂尾不进 events,tornTruncateTo 记下它的起点。
    func readStoredLog(path: String, expectedId: SessionId) throws -> StoredLog {
        let stable = try readStableJsonlFile(path)
        let location = SessionLocation(kind: "jsonl", path: path)
        let scan: StoredLogScan
        do {
            scan = try SessionFileFormat.scanLog(stable.bytes, expectedId: expectedId, location: location)
        } catch let error as SessionPersistenceError {
            // 还没带路径的拒绝在这里补上(index.ts:1094-1096);已带的不再重复。
            if case .formatUnsupported(let message, let errorLocation) = error, errorLocation == nil {
                throw SessionPersistenceError.formatUnsupported(
                    message: "\(message) (raw log: \(path))",
                    location: SessionLocation(kind: "jsonl", path: path))
            }
            if case .corruption(let detail) = error {
                throw SessionPersistenceError.corruption(
                    "session \"\(expectedId)\": stored log is corrupt: \(detail) (raw log: \(path))")
            }
            throw error
        }
        try assertStoredIdentity(path: path, meta: scan.header, expectedId: expectedId)
        try assertStoredId(expectedId, scan.header)
        try validateStoredEvents(meta: scan.header, events: scan.events, location: location)
        return StoredLog(
            header: scan.header,
            inheritedEventCount: scan.inheritedEventCount,
            events: scan.events,
            tornTruncateTo: scan.committedBytes < stable.bytes.count ? scan.committedBytes : nil,
            revision: SessionPersistenceRevision(stable.identity.revisionToken))
    }

    /// 读一份稳定的文件修订(generation.ts:255-278 的 readStableJsonlFile):stat → 读 → stat,
    /// 两次身份一致才算稳定;一次追加跨过两次读取时,退回第二次读到的已提交前缀,不再重试
    /// (避免在连续写者后面挨饿)。带一次重试。
    private func readStableJsonlFile(_ path: String) throws -> (bytes: Data, identity: FileIdentity) {
        var before = try Posix.statIdentity(path)
        var attempt = 0
        while true {
            let bytes = try Posix.readFile(path)
            let after = try Posix.statIdentity(path)
            if before == after {
                return (bytes, after)
            }
            if attempt >= 1 {
                return (Data(bytes.prefix(Int(before.size))), before)
            }
            attempt += 1
            before = after
        }
    }

    /// 只读头行,不碰正文(index.ts:1447-1504 的 readGenerationHeader,expectedId 可空)。
    /// ENOENT、空文件、解不开的头都返回 nil;版本拒绝与身份不符上抛。
    private func readHeaderRecord(path: String, expectedId: SessionId?) throws -> SessionHeader? {
        let first: String?
        do {
            first = try Posix.readFirstLine(path)
        } catch let error as POSIXError where error.isENOENT {
            return nil
        }
        guard let first, let value = JSONValue.parse(first) else { return nil }
        let header: SessionHeader
        do {
            header = try SessionFileFormat.decodeHeaderLine(value)
        } catch let error as SessionPersistenceError {
            switch error {
            case .formatUnsupported(let message, _):
                throw SessionPersistenceError.formatUnsupported(
                    message: formatRefusal(message, SessionLocation(kind: "jsonl", path: path)),
                    location: SessionLocation(kind: "jsonl", path: path))
            default:
                return nil
            }
        }
        try assertStoredIdentity(path: path, meta: header, expectedId: expectedId)
        return header
    }

    /// 拒绝指向别的身份的存储元数据(index.ts:1866-1894 的扁平版):请求 id 对不上、或头的 id
    /// 与 cwd 解不出这份文件本身,都按损坏拒。
    private func assertStoredIdentity(path: String, meta: SessionHeader, expectedId: SessionId?) throws {
        if let expectedId, meta.id != expectedId {
            throw SessionPersistenceError.corruption(
                "corrupt session log \"\(path)\": requested id \"\(expectedId)\" does not match header id \"\(meta.id)\"")
        }
        guard (try? assertUsableFileId(meta.id)) != nil else {
            throw SessionPersistenceError.corruption(
                "corrupt session log \"\(path)\": header id cannot name a storage path")
        }
        let expectedPath = logPath(meta.id)
        if path != expectedPath && !sameFile(path, expectedPath) {
            throw SessionPersistenceError.corruption(
                "corrupt session log \"\(path)\": header id \"\(meta.id)\" and cwd identify \"\(expectedPath)\"")
        }
    }

    /// 两种路径拼法是否落到同一个物理文件:大小写不敏感的文件系统上的别名不算错,
    /// 大小写敏感的存储上的身份检查不放松(index.ts:1914-1932)。
    private func sameFile(_ path: String, _ expectedPath: String) -> Bool {
        guard let actual = Posix.realpath(path), let expected = Posix.realpath(expectedPath) else {
            return false
        }
        return actual == expected
    }

    /// 持久追加一批校验过的事件,首次写时物化(index.ts:1146-1167)。
    func persistBatch(header: SessionHeader, events: [SessionEvent], isMaterialized: Bool, inheritedEventCount: SessionLogOffset) async throws {
        // 只在落盘这一处抹(ADR-0033 第 12 节):首批物化、追加、撕裂尾重写三种写入都汇到这里,
        // 内存里的日志不动;没接抹除器时一个字节都不变
        let prepared: [SessionEvent]
        if let redactor = options.textRedactor {
            prepared = events.map { $0.redactingFreeText(redactor) }
        } else {
            prepared = events
        }
        if isMaterialized {
            try await appendLines(header: header, events: prepared)
        } else {
            try await materialize(header: header, inheritedEventCount: inheritedEventCount, events: prepared)
            _ = stateLock.withLock { pending.removeValue(forKey: header.id) }
        }
    }

    /// 给显式 flush 的空会话物化一个只有头行的产物(index.ts:1170-1180)。
    func persistHeader(header: SessionHeader, inheritedEventCount: SessionLogOffset) async throws {
        try await materialize(header: header, inheritedEventCount: inheritedEventCount, events: [])
        _ = stateLock.withLock { pending.removeValue(forKey: header.id) }
    }

    /// 在这场会话的第一次新追加之前把撕裂的物理尾持久截掉(index.ts:1183-1192)。截掉的字节
    /// 数与会话 id 经 warningHandler 报出去——DSH 在这里打 logger.warn:恢复是值得知道的
    /// 事件,但绝不能让追加失败(index.ts:1191)。
    func truncateTornTail(header: SessionHeader, truncateTo: Int) throws {
        let path = logPath(header.id)
        let before = try Posix.fileSize(atPath: path)
        try Posix.repair(path, to: Int64(truncateTo))
        if let warningHandler = options.warningHandler {
            let discarded = max(0, before - Int64(truncateTo))
            warningHandler("session \"\(header.id)\" recovered from a torn tail; \(discarded) incomplete tail bytes were discarded")
        }
    }

    /// 给物化中的创建句柄拿跨进程写锁(index.ts:1224-1235):第一条日志字节发布之前。
    /// 对立编码产物的拒绝不搬——扁平布局只有一种编码。
    func acquireWriteLease(header: SessionHeader) throws -> SessionWriteLease {
        try SessionWriteLease.acquire(root: root, id: header.id)
    }

    /// 句柄关闭时的后端簿记(storage.ts:550-560):写句柄放下进程内的所有权席位;
    /// 从未物化的创建者什么都不留——这场会话从未存在。
    func releaseHandle(_ handle: JSONLSessionHandle, materialized: Bool) {
        stateLock.withLock {
            guard handle.access == .write else { return }
            writers.removeValue(forKey: handle.id)
            if !materialized {
                pending.removeValue(forKey: handle.id)
            }
        }
    }

    // MARK: - 实体化 / 追加 / 修复(index.ts:1537-1738)

    /// 原子写头行与第一批(temp-write、fsync、link 发布,index.ts:1540-1599 的扁平版)。
    private func materialize(header: SessionHeader, inheritedEventCount: SessionLogOffset, events: [SessionEvent]) async throws {
        let finalPath = logPath(header.id)
        // 绝不在一份已提交的日志上发布:materialize 是「后端以为全新」的会话的第一次写;这里已有
        // 文件意味着另一个会话共用这个 id——响亮拒绝(index.ts:1624-1634;create 已在 create 路
        // 上守过,这里是碰上竞态的兜底)。
        if try findLog(header.id) != nil {
            throw SessionPersistenceError.corruption(
                "refusing to materialize \"\(header.id)\": a log already exists on disk (open it instead)")
        }
        let content = try encodeMaterialization(header, inheritedEventCount, events)
        // 建根目录并让目录项崩溃持久:mkdir 0700,fsync 父目录(index.ts:1566-1571)。
        try Posix.mkdirP(root, 0o700)
        try Posix.syncDir(Posix.dirname(root))
        let tmp = try writeSyncedTempFile(finalPath, content)
        do {
            // link() 发布而不是 rename():link 对已存在的终点抛 EEXIST,两个进程并发实体化同一个
            // id 不可能互相覆盖;rename() 会静默覆盖(index.ts:1575-1578)。
            try Posix.link(tmp, finalPath)
        } catch {
            // 未发布的临时文件清掉(index.ts:1581-1586)。
            try? Posix.unlink(tmp)
            throw error
        }
        // link 成功——日志已发布。fsync 父目录,新目录项才崩溃持久(index.ts:1587-1590)。
        try Posix.syncDir(root)
        // 发布后的临时清理尽力而为:日志已持久,清不掉绝不能让追加抛错(index.ts:1592-1598)。
        try? Posix.unlink(tmp)
    }

    /// 临时文件写全量并 fsync(index.ts:1636-1646):`wx` 独占创建,0600。
    private func writeSyncedTempFile(_ finalPath: String, _ content: Data) throws -> String {
        let tmp = "\(finalPath).\(Posix.randomHexToken(6)).tmp"
        let fd = try Posix.openExclusiveWrite(tmp)
        defer { Posix.closeFD(fd) }
        try Posix.writeAll(fd, content)
        try Posix.fsyncFD(fd)
        return tmp
    }

    /// 头行加第一批的完整字节(index.ts:1648-1663 的 'none' 路):头行以换行结束;有事件时
    /// 事件行也以换行结束,两种行的边界不合并。
    private func encodeMaterialization(_ header: SessionHeader, _ inheritedEventCount: SessionLogOffset, _ events: [SessionEvent]) throws -> Data {
        var data = Data(try SessionFileFormat.encodeHeaderLine(header, inheritedEventCount: inheritedEventCount).utf8)
        data.append(0x0A)
        if !events.isEmpty {
            data += try SessionFileFormat.encodeEventBatch(events)
        }
        return data
    }

    /// 追加并 fsync 一批事件行(index.ts:1688-1716):落盘原语可注入(选项里的 batchAppender);
    /// 部分写或 sync 失败先回滚截断到旧长度再抛,回滚也失败时两个错一起报。
    private func appendLines(header: SessionHeader, events: [SessionEvent]) async throws {
        let content = try SessionFileFormat.encodeEventBatch(events)
        let path = logPath(header.id)
        let before = try Posix.fileSize(atPath: path)
        do {
            if let appender = options.batchAppender {
                try await appender(path, content)
            } else {
                try Posix.appendDurable(path, content)
            }
        } catch {
            do {
                try Posix.rollbackAppend(path, to: before)
            } catch let rollbackError {
                throw SessionAggregateError(
                    message: "failed to roll back append to \"\(path)\"", errors: [error, rollbackError])
            }
            throw error
        }
    }
}

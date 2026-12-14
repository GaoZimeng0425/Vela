import Darwin
import Foundation

/// 读写 ~/.vela 下的小配置 / 状态文件:读时先 open 再对同一个 fd 查(普通文件、大小,外加调用方的检查),从同一 fd 读——
/// 查与读之间文件被换掉也读不到别的;写时先写同目录的临时文件(创建即 600)、再原子改名、再 fsync 目录。
/// 写会替换掉路径上的符号链接本身(改名覆盖的是链接,不写穿到它指向的文件):状态文件由 app 自己写,不支持链到别处。
enum RegularFile {
    enum Failure: Error, Equatable {
        /// 打不开或读不出(原因);含符号链接还在、指向的文件没了
        case unreadable(String)
        /// 不是普通文件(目录、FIFO……)
        case notRegular
        /// 超过上限(字节)
        case tooLarge(Int)
        /// 调用方的检查没过(它给的说明)
        case refused(String)
        /// 写不进(原因)
        case unwritable(String)
    }

    /// 读;文件不存在(且不是断开的符号链接)返回 nil。符号链接按它指向的目标判。
    /// check:拿到 fstat 的结果后的额外检查(属主、权限……),返回说明就不读
    static func read(_ url: URL, maxBytes: Int, check: (stat) -> String? = { _ in nil }) -> Result<Data, Failure>? {
        // O_NONBLOCK:路径上要是个 FIFO,open 不挂住;O_NOCTTY:是终端设备也不接管
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else {
            let code = errno
            guard code == ENOENT else { return .failure(.unreadable(String(cString: strerror(code)))) }
            var link = stat()
            guard lstat(url.path, &link) == 0 else { return nil }
            return .failure(.unreadable("符号链接指向的文件不存在"))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.unreadable(String(cString: strerror(errno)))) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failure(.notRegular) }
        // 确认是普通文件后恢复阻塞读(O_NONBLOCK 只为 open 时不被 FIFO 挂住)
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
            return .failure(.unreadable(String(cString: strerror(errno))))
        }
        if let refusal = check(info) { return .failure(.refused(refusal)) }
        guard info.st_size <= maxBytes else { return .failure(.tooLarge(maxBytes)) }
        do {
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            return data.count <= maxBytes ? .success(data) : .failure(.tooLarge(maxBytes))
        } catch {
            return .failure(.unreadable(error.localizedDescription))
        }
    }

    /// 原子写:父目录不在就建(700)→ 同目录临时文件创建时就是 mode(不先 0644 再 chmod)→ 写完 fsync
    /// → 改名覆盖 → fsync 父目录(改名本身落盘)。任何一步失败都删掉临时文件
    static func write(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.unwritable("建不了目录 \(directory.path):\(error.localizedDescription)")
        }
        let temp = directory.appendingPathComponent("\(leftoverPrefix(of: url))\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else { throw Failure.unwritable(String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temp.path, url.path) == 0 else { throw Failure.unwritable(String(cString: strerror(errno))) }
        } catch let failure as Failure {
            unlink(temp.path)
            throw failure
        } catch {
            unlink(temp.path)
            throw Failure.unwritable(error.localizedDescription)
        }
        let directoryFD = open(directory.path, O_RDONLY | O_CLOEXEC)
        if directoryFD >= 0 {
            fsync(directoryFD)
            close(directoryFD)
        }
    }

    /// 清掉同一文件上次写到一半留下的临时文件(进程在改名前被杀):只认 write 起的名字——
    /// 「.<文件名>.」+ 36 位 UUID + 「.tmp」,别的文件不碰
    static func removeLeftovers(of url: URL) {
        let directory = url.deletingLastPathComponent()
        let prefix = leftoverPrefix(of: url)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            let middle = name.dropFirst(prefix.count).dropLast(".tmp".count)
            guard middle.count == 36, UUID(uuidString: String(middle)) != nil else { continue }
            unlink(directory.appendingPathComponent(name).path)
        }
    }

    private static func leftoverPrefix(of url: URL) -> String {
        ".\(url.lastPathComponent)."
    }
}

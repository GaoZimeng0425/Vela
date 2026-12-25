import Darwin
import Foundation
import Session
import Synchronization

/// 记下在跑的 `services` 进程(`.running.json`),下次启动清掉上回没退干净的(设计 c.5):
/// Vela 被强杀时收尾没机会跑,留下的会和新起的各报各的事。
final class PluginLeftovers: Sendable {
    struct Entry: Codable, Equatable {
        let pid: Int32
        /// 进程的启动时刻(微秒):号对、时刻也对才是同一个进程
        let started: Int64
        let plugin: String
    }

    private static let grace: TimeInterval = 1

    private let file: URL
    private let lock = Mutex(())

    init(file: URL) {
        self.file = file
    }

    func record(_ pid: Int32, plugin: String) {
        guard let started = Self.startTime(of: pid) else { return }
        update { $0.filter { $0.pid != pid } + [Entry(pid: pid, started: started, plugin: plugin)] }
    }

    func forget(_ pid: Int32) {
        update { $0.filter { $0.pid != pid } }
    }

    /// 收掉记着的、确实还是原来那个进程的整组:SIGTERM,最多等 1 秒,SIGKILL。堵住调用线程
    func clean() {
        let stale = read().filter { Self.startTime(of: $0.pid) == $0.started }
        for entry in stale { Self.signal(entry.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(Self.grace)
        while stale.contains(where: { kill(-$0.pid, 0) == 0 || kill($0.pid, 0) == 0 }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        // 组长已经退了(取不到启动时刻)的,组里还活着的照收:组没空之前这个号不会给别人
        for entry in stale where [entry.started, nil].contains(Self.startTime(of: entry.pid)) {
            Self.signal(entry.pid, SIGKILL)
        }
        update { _ in [] }
    }

    func read() -> [Entry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    private func update(_ change: ([Entry]) -> [Entry]) {
        lock.withLock { _ in
            let entries = read()
            let next = change(entries)
            guard next != entries else { return }
            do {
                try JSONEncoder().encode(next).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                DebugLog.write("插件:记不下在跑的进程 \(error.localizedDescription)")
            }
        }
    }

    /// 自成一组的整组发(组长退了也发得到),不是组长的只发给它
    private static func signal(_ pid: Int32, _ number: Int32) {
        if kill(-pid, number) != 0 { kill(pid, number) }
    }

    static func startTime(of pid: Int32) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var path: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&path, u_int(path.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }
}

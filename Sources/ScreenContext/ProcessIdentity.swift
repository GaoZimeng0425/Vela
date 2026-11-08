import Darwin
import Foundation

/// 票 C5(进程代 token):pid 不是稳定身份——退出后可能被新进程回收复用。
/// 「窗口身份 = 句柄 + 进程代」(agent-desktop Window Identity)的代的部分:
/// (pid, 启动时刻) 二元组才是。Vela 里跨时间持有 pid 的三处(前台存储 / primedPIDs /
/// 定向投递目标)都拿它防「同一个 pid 已经换了一个 app」的错认。
enum ProcessIdentity {
    /// 进程启动代:proc_pidinfo 读 pbi_start_tvsec/usec 打包。进程不存在 → nil。
    /// 调用方语义:**nil = 该 pid 当前无进程**(不区分退出与从未存在,够用);
    /// 同 pid 两次调用值相同 = 同一进程;不同 = pid 被回收。
    static func startToken(pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == pid  // pid 回收瞬间旧条目可能残留:自证身份
        else { return nil }
        // usec < 2^20,与左移后的 sec 拼接是单射(同 pid 值同 ⟺ 同一进程)
        return (info.pbi_start_tvsec << 20) | info.pbi_start_tvusec
    }
}

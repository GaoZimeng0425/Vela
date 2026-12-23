import Foundation
import Synchronization

/// 一个子进程组:组长是我们起的那个子进程,组里还有它起的、没有另立进程组的子孙。
///
/// 组号就是组长的进程号。组里还有人(含没收割的组长)时,系统不会把这个号再给别人(POSIX 对进程号重用的规定);
/// 人都没了以后会。所以每次发信号前先认一下:组长已经收割、这个号却又有进程在用 → 号已经换了主人,原来的组早没人了,不发。
/// 命令能活很久(放后台的不设上限),组空了、另立门户的子孙还占着输出管道时它仍算在跑,这一认不能省
struct ProcessGroup: Sendable {
    private let leader: pid_t
    private let leaderExit: ExitMark
    /// 自成一组 → 负的组号(整组);否则只发给它本身
    private let target: pid_t

    init(leader: pid_t, leaderExit: ExitMark) {
        self.leader = leader
        self.leaderExit = leaderExit
        // Foundation 让子进程自成一组。读不到组号说明它已经退出了(僵尸读不到,本机实测),它起的子孙还在组里:照自成一组算
        let group = getpgid(leader)
        target = group == leader || group == -1 ? -leader : leader
    }

    /// 整组发信号;组里没人了就什么也不做
    func signal(_ number: Int32) {
        guard !isNumberReused else { return }
        kill(target, number)
    }

    /// 组里还有没有收得到信号的(只剩僵尸的不算:内核对它们报 EPERM,本机实测)
    var isAlive: Bool { !isNumberReused && kill(target, 0) == 0 }

    private var isNumberReused: Bool {
        leaderExit.isSet && (kill(leader, 0) == 0 || errno == EPERM)
    }
}

/// 组长退出并收割了没有:退出通知里立起来,之后不再放下
final class ExitMark: Sendable {
    private let flag = Atomic(false)

    func set() { flag.store(true, ordering: .releasing) }
    var isSet: Bool { flag.load(ordering: .acquiring) }
}

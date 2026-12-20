import Foundation
import RemoteBridge

/// 各套件共用的小工具。fake tailscale 不走仓库资源(测试 target 没有资源声明),当场写进临时目录。
enum TestSupport {
    /// 每条测试一个独立的临时目录,测试完删
    static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cleanup(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 写一个可执行的脚本(测试自造的 fake tailscale,不占仓库资源位)
    @discardableResult
    static func writeScript(_ body: String, in dir: URL, name: String = "fake_tailscale.sh") throws -> String {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    /// fake `tailscale whois`:输出 herdr 实测的人读格式;`--deny` 以非零退出(模拟未知对端)。
    static let whoisOutputScript = """
        #!/bin/zsh
        for a in "$@"; do
          if [[ "$a" == "--deny" ]]; then
            print -u2 "no matching peer"
            exit 1
          fi
        done
        print -r -- "Machine:
          Name:          macbook-pro.tail31b91.ts.net
          ID:            njpXpjNee711CNTRL
          Addresses:     [100.119.43.15/32]
        User:
          Name:     gaozimeng0425@gmail.com
          ID:       1466102829001608"
        """

    /// fake `tailscale`:whois 挂住不退出(exec 让进程本体就是 sleep,看门狗能直接杀掉它)。
    /// 给 whois 超时的测试用;超时做成注入的小值,别真等 5 秒。
    static func hangingWhoisScript(seconds: Int, in dir: URL) throws -> String {
        try writeScript(
            """
            #!/bin/zsh
            exec /bin/sleep \(seconds)
            """, in: dir, name: "hanging_tailscale.sh")
    }
}

/// 监听事实的造法:测试不碰真网卡,事实全部手造
enum Facts {
    static func empty() -> ListenFacts {
        ListenFacts(tailscaleIPs: nil, local: [], defaultInterface: nil)
    }

    /// 只有回环(判不出方案)
    static func loopbackOnly() -> ListenFacts {
        ListenFacts(
            tailscaleIPs: nil,
            local: [InterfaceAddress(name: "lo0", address: "127.0.0.1")],
            defaultInterface: nil)
    }

    /// 「网络回来了」的形状:Tailscale 报了一个地址,而测试里的服务端只许绑回环——
    /// 让 `tailscale ip -4` 报 127.0.0.1,判方案走 Tailscale 档,绑的还是回环,不碰真网卡
    static func tailscaleOnLoopback() -> ListenFacts {
        ListenFacts(tailscaleIPs: ["127.0.0.1"], local: [], defaultInterface: nil)
    }

    /// 2026-12-17 那台 Mac 连着飞连的形状:隧道地址在 utun4、局域网地址在 en0
    static var macOnFeilian: ListenFacts {
        ListenFacts(
            tailscaleIPs: nil,
            local: [InterfaceAddress(name: "utun4", address: "192.168.56.114"), InterfaceAddress(name: "en0", address: "172.28.96.235")],
            defaultInterface: "en0")
    }

    static func onTailscale(_ others: [InterfaceAddress] = macOnFeilian.local) -> ListenFacts {
        ListenFacts(tailscaleIPs: ["100.119.43.15"], local: others, defaultInterface: "en0")
    }
}

/// 读令牌文件的内容(trim)
func readTokenFile(at url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
}

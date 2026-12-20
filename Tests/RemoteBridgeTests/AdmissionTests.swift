import Foundation
import RemoteBridge
import Testing

/// 准入按「网」问:监听地址在哪种网上,就放行那种网的网段(回环直接放行)。
/// 自 herdr 的 AdmissionTests 改来:网络档用接缝的 `RemoteNetwork`(tailscale 一档,飞连与局域网同一个档,回环只认本机)。
@Suite(.timeLimit(.minutes(1)))
struct AdmissionTests {

    @Test func eachNetworkRejectsInItsOwnWords() {
        #expect(RemoteNetwork.tailscale.admission.rejection == "只接受来自 Tailscale 网络的连接")
        #expect(RemoteNetwork.feilian.admission.rejection == "只接受来自飞连或局域网的连接")
        #expect(RemoteNetwork.lan.admission.rejection == "只接受来自飞连或局域网的连接")
        #expect(RemoteNetwork.loopback.admission.rejection == "只接受来自本机的连接")
    }

    /// 本机回环那一档:只放行回环地址,私网、Tailscale 网段都不认
    @Test(arguments: ["127.0.0.1", "127.8.8.8", "::1", "::ffff:127.0.0.1"])
    func loopbackAdmitsOnlyLoopback(host: String) {
        #expect(RemoteNetwork.loopback.admission.admits(host))
    }

    @Test(arguments: [
        "192.168.1.5", "10.0.0.1", "172.16.0.1", "100.64.0.1", "fd7a:115c:a1e0::1", "8.8.8.8", "example.com", "",
    ])
    func loopbackAdmitsNothingElse(host: String) {
        #expect(!RemoteNetwork.loopback.admission.admits(host))
    }

    /// Tailscale 网段与私网三段互斥:同一个非回环地址最多只有一种准入档放行
    /// (飞连与局域网共用一档,不算两种)
    @Test(arguments: [
        "100.64.0.1", "100.127.255.255", "fd7a:115c:a1e0::1", "::ffff:100.64.0.1",
        "10.0.0.1", "172.16.0.1", "192.168.1.5", "::ffff:192.168.1.5",
    ])
    func theTwoTiersNeverAdmitTheSameAddress(host: String) {
        #expect(TailscaleNetwork().admits(host) != FeilianNetwork().admits(host))
    }

    @Test(arguments: [
        "100.109.120.118", "100.64.0.1", "100.127.255.255", "fd7a:115c:a1e0::be2d:7877",
        "127.0.0.1", "::1", "::ffff:100.109.120.118", "::ffff:646d:7876", "[fd7a:115c:a1e0::1]",
        "fd7a:115c:a1e0::1%en0", " 100.64.0.1 ", "0:0:0:0:0:ffff:100.109.120.118",
    ])
    func tailscaleAllowsItsOwnRangesAndLoopback(host: String) {
        #expect(RemoteNetwork.tailscale.admission.admits(host))
    }

    @Test(arguments: [
        "", "192.168.1.5", "10.0.0.2", "100.63.255.255", "100.128.0.1", "::ffff:192.168.1.5",
        "fd7a:115c:a1e1::1", "fd00::1", "fe80::1", "example.ts.net", "localhost", "0.0.0.0",
        "[fd7a:115c:a1e0::1]:7791", "100.64.0.1:7791",
    ])
    func tailscaleRejectsEverythingElse(host: String) {
        #expect(!RemoteNetwork.tailscale.admission.admits(host))
    }

    /// 飞连与局域网的档:放行 IPv4 私网三段加回环,含 IPv4-mapped IPv6 按 IPv4 判
    @Test(arguments: [
        "10.0.0.1", "10.255.255.254", "172.16.0.1", "172.31.255.255", "192.168.0.1", "192.168.255.255",
        "::ffff:192.168.1.5", "172.28.96.60", "192.168.58.204", "192.168.56.114", "127.0.0.1", "::1",
    ])
    func feilianAndLanAllowPrivateRangesAndLoopback(host: String) {
        #expect(RemoteNetwork.feilian.admission.admits(host))
        #expect(RemoteNetwork.lan.admission.admits(host))
    }

    /// Tailscale 网段、链路本地、公网、域名在飞连/局域网档一律不放行
    @Test(arguments: [
        "9.255.255.255", "11.0.0.0", "172.15.255.255", "172.32.0.0", "192.167.1.1", "192.169.1.1",
        "::ffff:100.64.0.1", "100.64.0.1", "100.127.255.255", "fd7a:115c:a1e0::1", "169.254.1.1",
        "8.8.8.8", "example.com", "",
    ])
    func feilianRejectsEverythingOutsideThePrivateRanges(host: String) {
        #expect(!RemoteNetwork.feilian.admission.admits(host))
    }

    /// grpc 的 remotePeer 认不出的形状(unix 套接字、未知)哪种网都不放行
    @Test(arguments: ["unix:/tmp/sock", "<unknown>"])
    func unparseablePeersAreAdmittedByNoNetwork(peer: String) {
        #expect(RemoteNetwork.allCases.allSatisfy { !$0.admission.admits(peer) })
    }
}

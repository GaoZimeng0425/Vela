import Foundation
import Testing

@testable import RemoteBridge

/// 对外的状态值:「连着」怎么判、地址怎么写给人看
struct RemoteStatusTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test("连着的手机:最近 5 分钟内调过用的才算;清单按最近一次调用排")
    func connectedPeers() {
        let fresh = RemotePeer(address: "192.168.1.8", network: .lan, lastCall: now.addingTimeInterval(-10))
        let edge = RemotePeer(address: "10.0.0.3", network: .feilian, lastCall: now.addingTimeInterval(-RemotePeer.connectedWindow))
        let stale = RemotePeer(address: "192.168.1.9", network: .lan, lastCall: now.addingTimeInterval(-RemotePeer.connectedWindow - 1))
        let status = RemoteStatus(phase: .listening, listeners: [], peers: [stale, fresh, edge])
        #expect(status.connectedPeers(at: now) == [fresh, edge])
        #expect(RemoteStatus.off.connectedPeers(at: now).isEmpty)
    }

    @Test("在听的地址写给人看:地址(网络),配对码里写地址:端口")
    func listenerTexts() {
        let lan = RemoteListener(address: "192.168.1.5", port: 7791, network: .lan)
        #expect(lan.hostAndPort == "192.168.1.5:7791")
        #expect(lan.network.describes(address: lan.address) == "192.168.1.5(局域网)")
        #expect(RemoteNetwork.feilian.title == "飞连" && RemoteNetwork.tailscale.title == "Tailscale")
        // 给用户看的是地址所在的网,不是准入档:局域网地址写「局域网」,回环写「本机」
        #expect(RemoteNetwork.loopback.describes(address: "127.0.0.1") == "127.0.0.1(本机)")
        // 同一个地址在两种网络上各听一份,是两个条目
        #expect(lan.id != RemoteListener(address: "192.168.1.5", port: 7791, network: .feilian).id)
    }

    @Test("应用版本:契约名与修订号定死;测试进程里读不到 app 包,两项是空的")
    func appVersion() {
        #expect(AppVersion.contract == "vela.remote.v1" && AppVersion.contractRevision == 1)
        #expect(AppVersion.runningApp.version.isEmpty && AppVersion.runningApp.build.isEmpty)
    }
}

import Foundation
import RemoteBridge
import RemoteBridgeProto
import Testing
@testable import Vela

/// 推送的数据源(ADR-0061):推一条叫一次订阅方、窗口内的留给重连的手机、过了窗口的与超条的丢掉
@Suite(.timeLimit(.minutes(5)))
@MainActor
struct PhonePushSourceTests {
    private final class Clock {
        var time = Date(timeIntervalSince1970: 1_700_000_000)
    }

    private func push(_ id: String) -> Vela_Remote_V1_Push {
        .with {
            $0.pushID = id
            $0.kind = .scheduleDone
            $0.title = "定时「早报」做完了"
        }
    }

    @Test("推一条叫一次订阅方,按先后留着;过了 10 分钟的丢掉;窗口内连上来的手机拿得到")
    func postsAreKeptForTheReplayWindow() {
        let clock = Clock()
        let source = PhonePushSource(now: { clock.time })
        var posted: [String] = []
        source.onPost = { posted.append($0.pushID) }
        let start = clock.time

        source.post(push("a"), at: start)
        clock.time = start.addingTimeInterval(5 * 60)
        source.post(push("b"))
        #expect(posted == ["a", "b"])
        #expect(source.recentPushes().map(\.pushID) == ["a", "b"])

        // 11 分钟后:a 过了窗口,b 还在
        clock.time = start.addingTimeInterval(11 * 60)
        #expect(source.recentPushes().map(\.pushID) == ["b"])
        clock.time = start.addingTimeInterval(20 * 60)
        #expect(source.recentPushes().isEmpty)
    }

    @Test("超过 64 条:即使都还在窗口里,最旧的翻掉")
    func keepsAtMostTheLimit() {
        let clock = Clock()
        let source = PhonePushSource(now: { clock.time })
        for index in 0..<(PhonePushSource.keepLimit + 2) { source.post(push("p\(index)")) }
        let ids = source.recentPushes().map(\.pushID)
        #expect(ids.count == PhonePushSource.keepLimit)
        #expect(ids.first == "p2" && ids.last == "p\(PhonePushSource.keepLimit + 1)")
    }

    @Test("接线:数据源与推送服务成对,清单每次算都给同一个服务实例")
    func wiredSharesOneService() {
        let wired = PhonePushSource.wired()
        #expect(wired.services().count == 1)
        #expect((wired.services().first as? RemotePushService) === wired.service)
    }
}

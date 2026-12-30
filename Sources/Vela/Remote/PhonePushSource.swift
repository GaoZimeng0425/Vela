import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto

/// 手机推送的数据源(ADR-0059):记最近 [replayWindow] 内推的(断线重连的手机补拿),新推的经 `onPost` 给推送流。
/// 活在进程全程(组装根持有):没手机连着时推的也记着,窗口内连上来就拿得到;过了窗口的丢掉(那是历史,打开 App 就看得到)。
/// 与 `PhoneApprovalSource` 同一种分工:RemoteBridge 只认 `RemotePushSource`,Vela 的东西在这里折算
@MainActor
final class PhonePushSource: RemotePushSource {
    /// 留多久供重连补拿
    nonisolated static let replayWindow: TimeInterval = 10 * 60
    /// 最多留多少条(超过的即使还在窗口里也翻掉最旧的)
    nonisolated static let keepLimit = 64

    private struct Entry {
        let at: Date
        let push: Vela_Remote_V1_Push
    }

    /// 旧 → 新
    private var entries: [Entry] = []
    private let now: @MainActor () -> Date

    /// 推送流订阅的那一位(`RemotePushService` 在第一条流打开时设、最后一条走了清);测试可以自己接
    var onPost: (@MainActor (Vela_Remote_V1_Push) -> Void)?

    init(now: @escaping @MainActor () -> Date = Date.init) {
        self.now = now
    }

    /// 推一条:记下(过了窗口的顺手丢掉)、叫流
    func post(_ push: Vela_Remote_V1_Push, at date: Date? = nil) {
        entries.append(Entry(at: date ?? now(), push: push))
        trim()
        onPost?(push)
    }

    // MARK: - RemotePushSource

    func recentPushes() -> [Vela_Remote_V1_Push] {
        trim()
        return entries.map(\.push)
    }

    // MARK: - 组装根的装配

    /// 接线(同 `PhoneApprovalSource.wired`):数据源适配 + 推送服务,`services` 每次起服务端时算一遍、返回同一个服务实例
    @MainActor
    static func wired()
        -> (source: PhonePushSource, service: RemotePushService,
            services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhonePushSource()
        let service = RemotePushService(source: source)
        return (source, service, { [service] in [service] })
    }

    /// 丢掉过了窗口的与超条的
    private func trim() {
        let time = now()
        entries.removeAll { time.timeIntervalSince($0.at) > Self.replayWindow }
        if entries.count > Self.keepLimit { entries.removeFirst(entries.count - Self.keepLimit) }
    }
}

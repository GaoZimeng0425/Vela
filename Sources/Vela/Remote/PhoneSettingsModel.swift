import AppKit
import Combine
import Foundation
import RemoteBridge

/// 「手机」页的数据(ADR-0036 第 3.7 节):要不要监听(记在设置里,重启照旧)、远程服务现在的状态,
/// 以及由状态算出来给人看的几样(在听的地址、连着的手机、配对二维码)。
/// 页面只读它;开关与换令牌只经这里,别处没有第二个入口
@MainActor
final class PhoneSettingsModel: ObservableObject {
    /// 开关记在设置里的键
    static let listeningKey = "vela.remote.listening"

    /// 「连着的手机」里的一行
    struct PeerRow: Equatable, Identifiable {
        /// 来源地址
        let address: String
        /// 所在的网络,与「连着」还是「最近一次调用」的时刻
        let detail: String
        var id: String { address }
    }

    /// 用户打开了监听(想开);实际听没听成看 `status.phase`
    @Published private(set) var listening: Bool
    /// 远程服务现在的状态
    @Published private(set) var status: RemoteStatus
    /// 在听的地址,一行一个:`地址:端口(网络)`
    @Published private(set) var listenerTexts: [String] = []
    /// 连过的手机,最近一次调用在前
    @Published private(set) var peerRows: [PeerRow] = []
    /// 配对二维码;没在监听是 nil
    @Published private(set) var pairingImage: NSImage?
    /// `pairingImage` 是按哪一段配对码画的:码没变就不重画(状态每报一次都会重新算一遍)
    private var pairingPayload: String?
    /// 上一次换令牌没成的原因;成了或下一次尝试时清掉
    @Published private(set) var tokenFailure: String?

    private let remote: any RemoteServing
    private let defaults: UserDefaults
    private let makeCodeImage: (String) -> NSImage?
    private let now: () -> Date
    /// 时刻怎么写给人看
    private let timeFormat = Date.FormatStyle(date: .omitted, time: .shortened)

    /// - Parameters:
    ///   - restore: 上次退出时开着,启动就把监听打开(默认不监听说的是「没开过」的情形)
    ///   - makeCodeImage: 配对码原文画成二维码(怎么画归调用方,这里只转交)
    init(remote: any RemoteServing, defaults: UserDefaults = .standard, restore: Bool = true,
         now: @escaping () -> Date = Date.init, makeCodeImage: @escaping (String) -> NSImage?) {
        self.remote = remote
        self.defaults = defaults
        self.now = now
        self.makeCodeImage = makeCodeImage
        listening = defaults.bool(forKey: Self.listeningKey)
        status = remote.status
        derive()
        remote.onStatusChange = { [weak self] status in self?.apply(status) }
        if restore, listening {
            Task { await remote.setListening(true) }
        }
    }

    /// 打开 / 关掉监听:记进设置,再交给远程服务
    func setListening(_ on: Bool) {
        listening = on
        defaults.set(on, forKey: Self.listeningKey)
        Task { await remote.setListening(on) }
    }

    /// 换令牌:配过对的手机全部作废。没成的原因留在 `tokenFailure`
    func rotateToken() async {
        tokenFailure = nil
        do {
            try await remote.rotateToken()
        } catch {
            tokenFailure = "换令牌没成:\(error.localizedDescription)"
        }
        // 远程服务重起时会报一次状态;没在监听时不会有状态变化,配对码的内容却也换了
        derive()
    }

    /// 想开但这会儿听不了的原因
    var blockedReason: String? {
        if case .blocked(let reason) = status.phase { reason } else { nil }
    }

    private func apply(_ status: RemoteStatus) {
        self.status = status
        derive()
    }

    /// 给人看的几样都从当前状态算;换令牌后再算一遍(配对码里的令牌换了)。
    /// 二维码只跟着配对码走:码没换就不重画
    private func derive() {
        listenerTexts = status.listeners.map { "\($0.address):\($0.port)(\($0.network.title))" }
        let now = now()
        peerRows = status.peers.map { peer in
            PeerRow(
                address: peer.address,
                detail: "\(peer.network.title) · " + (peer.isConnected(at: now) ? "连着" : "最近调用 \(peer.lastCall.formatted(timeFormat))"))
        }
        let payload = remote.pairingCode()?.payload
        guard payload != pairingPayload else { return }
        pairingPayload = payload
        pairingImage = payload.flatMap(makeCodeImage)
    }
}

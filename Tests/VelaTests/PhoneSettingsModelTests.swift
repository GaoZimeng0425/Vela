import AppKit
import RemoteBridge
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 「手机」页的数据(ADR-0036 第 3.7 节):开关记在设置里、状态跟过去、几样给人看的东西怎么写。
/// 远程服务用假件
@MainActor
@Suite("PhoneSettingsModel", .timeLimit(.minutes(5)))
struct PhoneSettingsModelTests {
    /// 远程服务的假件:记下调用,状态由测试摆
    @MainActor
    final class FakeRemote: RemoteServing {
        var status = RemoteStatus.off {
            didSet { onStatusChange?(status) }
        }

        var onStatusChange: (@MainActor (RemoteStatus) -> Void)?
        var listeningCalls: [Bool] = []
        var rotateError: Error?
        private(set) var rotations = 0
        var code: RemotePairingCode?

        func setListening(_ listening: Bool) async { listeningCalls.append(listening) }
        func rotateToken() async throws {
            rotations += 1
            if let rotateError { throw rotateError }
        }

        func pairingCode() -> RemotePairingCode? { code }
    }

    struct Failure: Error, LocalizedError {
        var errorDescription: String? { "写不了盘" }
    }

    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let listening = RemoteStatus(
        phase: .listening,
        listeners: [RemoteListener(address: "192.168.1.5", port: 7791, network: .lan),
                    RemoteListener(address: "10.8.0.2", port: 7791, network: .feilian)],
        peers: [RemotePeer(address: "192.168.1.8", network: .lan, lastCall: Date(timeIntervalSince1970: 1_700_000_000 - 20)),
                RemotePeer(address: "10.8.0.9", network: .feilian, lastCall: Date(timeIntervalSince1970: 1_700_000_000 - 600))])

    /// 一次性的设置仓,不碰用户真实的设置
    private func makeDefaults() -> UserDefaults {
        let name = TestTempRoot.suiteName("phone-settings")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("默认不开:没记过开关就是关着,不去动远程服务")
    func startsOff() async {
        let remote = FakeRemote()
        let model = PhoneSettingsModel(remote: remote, defaults: makeDefaults(), now: { self.now }, makeCodeImage: { _ in nil })
        #expect(!model.listening && model.status == .off)
        #expect(model.blockedReason == nil && model.pairingImage == nil && model.peerRows.isEmpty)
        await Task.yield()
        #expect(remote.listeningCalls.isEmpty)
    }

    @Test("打开 / 关掉:记进设置,再交给远程服务;重启后照旧")
    func toggleIsRemembered() async {
        let remote = FakeRemote()
        let defaults = makeDefaults()
        let model = PhoneSettingsModel(remote: remote, defaults: defaults, now: { self.now }, makeCodeImage: { _ in nil })
        model.setListening(true)
        #expect(defaults.bool(forKey: PhoneSettingsModel.listeningKey) && model.listening)
        #expect(await TestWaits.untilOnMain { remote.listeningCalls == [true] })

        // 重启:新的模型读到「开着」,启动就把监听打开
        let again = FakeRemote()
        let restored = PhoneSettingsModel(remote: again, defaults: defaults, now: { self.now }, makeCodeImage: { _ in nil })
        #expect(restored.listening)
        #expect(await TestWaits.untilOnMain { again.listeningCalls == [true] })

        model.setListening(false)
        #expect(!defaults.bool(forKey: PhoneSettingsModel.listeningKey))
        #expect(await TestWaits.untilOnMain { remote.listeningCalls == [true, false] })
    }

    @Test("状态跟过来:在听的地址一行一个,连着的写「连着」,断开的写最近一次调用的时刻")
    func derivesRows() {
        let remote = FakeRemote()
        let model = PhoneSettingsModel(remote: remote, defaults: makeDefaults(), now: { self.now }, makeCodeImage: { _ in nil })
        remote.status = listening
        #expect(model.status == listening)
        #expect(model.listenerTexts == ["192.168.1.5:7791(局域网)", "10.8.0.2:7791(飞连)"])
        #expect(model.peerRows == [
            PhoneSettingsModel.PeerRow(address: "192.168.1.8", detail: "局域网 · 连着"),
            PhoneSettingsModel.PeerRow(address: "10.8.0.9", detail: "飞连 · 最近调用 \(Date(timeIntervalSince1970: 1_700_000_000 - 600).formatted(Date.FormatStyle(date: .omitted, time: .shortened)))"),
        ])
        #expect(model.blockedReason == nil)

        remote.status = RemoteStatus(phase: .blocked("本机现在没有可连的地址"))
        #expect(model.blockedReason == "本机现在没有可连的地址" && model.listenerTexts.isEmpty)
    }

    @Test("配对二维码:远程服务给出配对码才有;没在监听没有;码没换不重画")
    func pairingImage() {
        let remote = FakeRemote()
        var drawn: [String] = []
        let model = PhoneSettingsModel(remote: remote, defaults: makeDefaults(), now: { self.now }, makeCodeImage: { payload in
            drawn.append(payload)
            return NSImage(size: NSSize(width: 2, height: 2))
        })
        #expect(model.pairingImage == nil && drawn.isEmpty)

        remote.code = RemotePairingCode(payload: "{\"v\":1}", hosts: ["192.168.1.5:7791"])
        remote.status = listening
        #expect(model.pairingImage?.size == NSSize(width: 2, height: 2) && drawn == ["{\"v\":1}"])

        // 手机调了用,状态又报了一次,配对码没变:不重画
        remote.status = RemoteStatus(
            phase: .listening, listeners: listening.listeners,
            peers: [RemotePeer(address: "192.168.1.8", network: .lan, lastCall: self.now)])
        #expect(model.peerRows.first?.detail == "局域网 · 连着" && drawn.count == 1)

        remote.code = nil
        remote.status = .off
        #expect(model.pairingImage == nil && drawn.count == 1)
    }

    @Test("换令牌:成了不出错,配对码换过的会重画;没成把原因留下")
    func rotateToken() async {
        let remote = FakeRemote()
        var drawn = 0
        let model = PhoneSettingsModel(remote: remote, defaults: makeDefaults(), now: { self.now }, makeCodeImage: { _ in
            drawn += 1
            return nil
        })
        remote.code = RemotePairingCode(payload: "旧", hosts: [])
        await model.rotateToken()
        #expect(remote.rotations == 1 && model.tokenFailure == nil && drawn == 1)

        remote.rotateError = Failure()
        await model.rotateToken()
        #expect(model.tokenFailure == "换令牌没成:写不了盘")

        remote.rotateError = nil
        await model.rotateToken()
        #expect(model.tokenFailure == nil)
    }
}

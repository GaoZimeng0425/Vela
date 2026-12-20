import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import RemoteBridge
import RemoteBridgeProto
import TestWaits
import Testing

@testable import RemoteBridge

/// `RemoteBridge` 的行为:状态机(默认关、幂等、blocked)、真起回环服务端 + 真客户端的
/// 鉴权与版本调用、配对码、换令牌、端口被占、重判与代校验、连着的手机清单。
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct RemoteBridgeTests {

    private let dir: URL
    private let tokenURL: URL
    private let version = AppVersion(version: "1.2.3", build: "99")
    /// 注入的「现在」:peers 的时刻断言按它对
    private let nowDate = Date(timeIntervalSince1970: 1_000_000)

    init() throws {
        dir = try TestSupport.makeTempDir()
        tokenURL = dir.appendingPathComponent("token")
    }

    // MARK: - 造件

    /// 默认只监听回环、端口内核随机、时刻注入;事实给空的(回环绑定不看网络,不给测试碰真网卡)。
    /// `clock` 给了就按它读「现在」(清扫的测试要拨时间)
    private func makeBridge(
        port: Int = 0,
        host: String? = "127.0.0.1",
        clock: TestClock? = nil,
        sweepInterval: Duration = .seconds(30),
        probe: (@Sendable () async -> ListenFacts)? = nil
    ) -> RemoteBridge {
        let now: @Sendable () -> Date
        if let clock {
            now = { clock.read }
        } else {
            now = { nowDate }
        }
        return RemoteBridge(
            version: version, tokenURL: tokenURL, port: port, host: host,
            deviceName: "测试的 Mac", now: now, sweepInterval: sweepInterval,
            probe: probe ?? { Facts.empty() })
    }

    private func withClient<R: Sendable>(
        port: Int, token: String?,
        _ body: @Sendable (Vela_Remote_V1_MetaService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_MetaService.Client(wrapping: client))
        }
    }

    private nonisolated func versionRequest(token: String?) -> GRPCCore.ClientRequest<Vela_Remote_V1_GetVersionRequest> {
        var metadata = Metadata()
        if let token { metadata.addString(token, forKey: "authorization") }
        return GRPCCore.ClientRequest(message: Vela_Remote_V1_GetVersionRequest(), metadata: metadata)
    }

    private nonisolated var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    // MARK: - 开关与状态

    /// 1. 默认不监听、状态 .off;打开 → .listening,listeners 只有回环一个
    @Test func startsOffThenListensOnLoopbackOnly() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        #expect(bridge.status == .off)
        #expect(!FileManager.default.fileExists(atPath: tokenURL.path))  // 不开监听不落令牌文件

        var reported: [RemoteStatus] = []
        bridge.onStatusChange = { reported.append($0) }
        await bridge.setListening(true)
        #expect(bridge.status.phase == .listening)
        #expect(bridge.status.listeners.count == 1)
        #expect(bridge.status.listeners.first?.address == "127.0.0.1")
        #expect(bridge.status.listeners.first?.network == .loopback)  // 回环上听,记成「本机」而不是局域网
        #expect((bridge.status.listeners.first?.port ?? 0) > 0)
        #expect(reported.last?.phase == .listening)  // 每次变化都报了一次,最后一报就是现在的样子

        await bridge.setListening(false)
        #expect(bridge.status == .off)
        #expect(reported.last == .off)
    }

    /// 8. 关掉 → .off,之后客户端连不上
    @Test func afterStopAClientCannotConnect() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        await bridge.setListening(false)
        #expect(bridge.status == .off)
        do {
            _ = try await withClient(port: port, token: "x") { meta in
                try await meta.getVersion(request: self.versionRequest(token: "x"), options: self.options)
            }
            Issue.record("停机后不应连得上")
        } catch {
            // 连不上即对(连接被拒、流被拒都算)
        }
    }

    /// 9. 重复打开、重复关掉都不出错、状态不变
    @Test func repeatedTogglesAreHarmless() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let listening = bridge.status
        await bridge.setListening(true)
        #expect(bridge.status == listening)
        await bridge.setListening(false)
        await bridge.setListening(false)
        #expect(bridge.status == .off)
        await bridge.setListening(true)  // 关了还能再开
        #expect(bridge.status.phase == .listening)
        await bridge.setListening(false)
    }

    // MARK: - 调用

    /// 2. 带对令牌调 GetVersion → 回注入的版本、契约名、修订号
    @Test func getVersionRepliesWithTheInjectedVersion() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        let token = try readTokenFile(at: tokenURL)
        let reply = try await withClient(port: port, token: token) { meta in
            try await meta.getVersion(request: self.versionRequest(token: token), options: self.options)
        }
        #expect(reply.appVersion == "1.2.3" && reply.build == "99")
        #expect(reply.contract == "vela.remote.v1" && reply.contractRevision == 1)
        await bridge.setListening(false)
    }

    /// 3. 不带令牌 / 令牌错 → UNAUTHENTICATED,message 以前缀 `unauthorized` 开头
    @Test func callsWithoutOrWithAWrongTokenAreRejected() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        for token in [nil, "wrong"] {
            do {
                _ = try await withClient(port: port, token: token) { meta in
                    try await meta.getVersion(request: self.versionRequest(token: token), options: self.options)
                }
                Issue.record("令牌 \(token.map { String($0.prefix(4)) } ?? "缺失") 应被拒")
            } catch let error as RPCError {
                #expect(error.code == .unauthenticated)
                #expect(error.message.hasPrefix("unauthorized: "))
            }
        }
        await bridge.setListening(false)
    }

    /// 4. 没注册的服务(ConversationService.Open)→ UNIMPLEMENTED
    @Test func unregisteredServicesAreUnimplemented() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        let token = try readTokenFile(at: tokenURL)
        do {
            try await withGRPCClient(
                transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
            ) { client in
                let conversation = Vela_Remote_V1_ConversationService.Client(wrapping: client)
                // 流式调用的状态要在读消息时才浮出来:得迭代,不能拿住响应不看
                _ = try await conversation.open(
                    request: GRPCCore.ClientRequest(
                        message: Vela_Remote_V1_OpenConversationRequest(),
                        metadata: self.metadata(token: token)),
                    options: self.options
                ) { response in
                    for try await _ in response.messages {}
                    return true
                }
                Issue.record("没注册的服务应得 UNIMPLEMENTED")
            }
        } catch let error as RPCError {
            #expect(error.code == .unimplemented)
        }
        await bridge.setListening(false)
    }

    private nonisolated func metadata(token: String) -> Metadata {
        var metadata = Metadata()
        metadata.addString(token, forKey: "authorization")
        return metadata
    }

    /// 5. 调过之后 status.peers 里有 127.0.0.1,时刻是注入的「现在」
    @Test func authenticatedCallsRecordThePeer() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        let token = try readTokenFile(at: tokenURL)
        _ = try await withClient(port: port, token: token) { meta in
            try await meta.getVersion(request: self.versionRequest(token: token), options: self.options)
        }
        // 记账是异步跳回主线程的一笔,等它到
        #expect(await TestWaits.untilOnMain { bridge.status.peers.count == 1 })
        let peer = try #require(bridge.status.peers.first)
        #expect(peer.address == "127.0.0.1")
        #expect(peer.network == .loopback)
        #expect(peer.lastCall == nowDate)
        // 同一部手机再调几次还是一条
        _ = try await withClient(port: port, token: token) { meta in
            try await meta.getVersion(request: self.versionRequest(token: token), options: self.options)
        }
        #expect(await TestWaits.untilOnMain { bridge.status.peers.count == 1 })
        await bridge.setListening(false)
        #expect(bridge.status.peers.isEmpty)  // 停机清空
    }

    // MARK: - 配对码

    /// 6. pairingCode():监听时有、hosts[0] 是 127.0.0.1:端口、JSON 能解回、令牌与文件一致;没监听是 nil
    @Test func pairingCodeOnlyWhenListening() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        #expect(bridge.pairingCode() == nil)
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        let pairing = try #require(bridge.pairingCode())
        #expect(pairing.hosts == ["127.0.0.1:\(port)"])
        guard case .ok(let payload) = parsePairPayload(pairing.payload) else {
            Issue.record("配对码应能被 parsePairPayload 解回")
            return
        }
        #expect(payload.host == "127.0.0.1" && payload.port == port)
        let fileToken = try readTokenFile(at: tokenURL)
        #expect(payload.token == fileToken)
        #expect(payload.name == "测试的 Mac")
        await bridge.setListening(false)
        #expect(bridge.pairingCode() == nil)
    }

    // MARK: - 换令牌

    /// 7. rotateToken() 后旧令牌被拒、新令牌通过、文件内容换了、权限仍是 0600、peers 清空
    @Test func rotateTokenInvalidatesTheOldOne() async throws {
        defer { TestSupport.cleanup(dir) }
        let bridge = makeBridge()
        await bridge.setListening(true)
        let oldToken = try readTokenFile(at: tokenURL)
        var reported: [RemoteStatus] = []
        bridge.onStatusChange = { reported.append($0) }
        try await bridge.rotateToken()
        // 重起的那一小段里在听的地址不清空(页面不会闪一下「监听中但没有地址」)
        #expect(!reported.contains { status in
            if case .listening = status.phase { return status.listeners.isEmpty }
            return false
        })
        #expect(bridge.status.phase == .listening)  // 带新令牌重起完毕
        #expect(bridge.status.peers.isEmpty)
        let newToken = try readTokenFile(at: tokenURL)
        #expect(newToken != oldToken)
        let attrs = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.uint16Value == 0o600)

        let port = bridge.status.listeners.first?.port ?? 0
        do {
            _ = try await withClient(port: port, token: oldToken) { meta in
                try await meta.getVersion(request: self.versionRequest(token: oldToken), options: self.options)
            }
            Issue.record("旧令牌应被拒")
        } catch let error as RPCError {
            #expect(error.code == .unauthenticated)
        }
        let reply = try await withClient(port: port, token: newToken) { meta in
            try await meta.getVersion(request: self.versionRequest(token: newToken), options: self.options)
        }
        #expect(reply.contract == "vela.remote.v1")
        await bridge.setListening(false)
    }

    // MARK: - 连着的手机清单的清扫

    /// 13. 手机断了之后不会再有调用进来替它掉线,清单自己按时清:5 分钟没调用,从「连着」翻成「最近调用」
    /// (再报一次状态,页面跟着改字);30 分钟没调用,从清单里去掉。时间按注入的钟拨
    @Test func silentPeersAgeOutWithoutANewCall() async throws {
        defer { TestSupport.cleanup(dir) }
        let clock = TestClock(nowDate)
        var reported: [RemoteStatus] = []
        let bridge = makeBridge(clock: clock, sweepInterval: .milliseconds(20))
        bridge.onStatusChange = { reported.append($0) }
        await bridge.setListening(true)
        let port = bridge.status.listeners.first?.port ?? 0
        let token = try readTokenFile(at: tokenURL)
        _ = try await withClient(port: port, token: token) { meta in
            try await meta.getVersion(request: self.versionRequest(token: token), options: self.options)
        }
        #expect(await TestWaits.untilOnMain { bridge.status.peers.count == 1 })
        let calls = reported.count  // 记账那一报已经到了

        // 过了「连着」的窗口:还在清单里,但状态又报了一次
        clock.advance(by: RemotePeer.connectedWindow + 60)
        #expect(await TestWaits.untilOnMain { reported.count > calls })
        #expect(bridge.status.peers.count == 1)
        #expect(bridge.status.connectedPeers(at: clock.read).isEmpty)

        // 再放一会儿,到了不再记着的窗口:从清单里去掉
        clock.advance(by: RemotePeer.rememberedWindow)
        #expect(await TestWaits.untilOnMain { bridge.status.peers.isEmpty })
        await bridge.setListening(false)
    }

    // MARK: - 端口被占

    /// 10. 端口被占 → .blocked,原因里看得出是起不来;松开后再开能恢复。
    /// (被占的服务端起不来要过完 5 次整体重建,这条要几秒。)
    @Test func anOccupiedPortIsBlockedAndRecoversWhenFreed() async throws {
        defer { TestSupport.cleanup(dir) }
        let occupied = try PortOccupier.occupyFreeLoopbackPort()
        let bridge = makeBridge(port: occupied.port)
        await bridge.setListening(true)
        guard case .blocked(let reason) = bridge.status.phase else {
            Issue.record("端口被占应是 .blocked,实际 \(bridge.status.phase)")
            return
        }
        #expect(reason.contains("起不来"))
        await bridge.setListening(false)
        #expect(bridge.status == .off)
        occupied.release()
        await bridge.setListening(true)
        #expect(bridge.status.phase == .listening)
        #expect(bridge.status.listeners.first?.port == occupied.port)
        await bridge.setListening(false)
    }

    // MARK: - 重判

    /// 11. 「想开但没有可连地址」→ .blocked;事实变了(注入的 probe 换一份)重判 → .listening
    @Test func blockedWithoutAddressesThenListeningAfterFactsChange() async throws {
        defer { TestSupport.cleanup(dir) }
        let box = ProbeBox(Facts.empty())
        let bridge = makeBridge(host: nil, probe: box.probe)  // 自动判定,事实手造
        await bridge.setListening(true)
        guard case .blocked = bridge.status.phase else {
            Issue.record("没有可连地址应是 .blocked,实际 \(bridge.status.phase)")
            return
        }
        box.set(Facts.tailscaleOnLoopback())  // 网络回来了
        await bridge.addressesChanged()  // 重判入口(测试直接调,不靠真改网络)
        #expect(bridge.status.phase == .listening)
        #expect(bridge.status.listeners.map(\.address) == ["127.0.0.1"])
        await bridge.setListening(false)
    }

    /// 12. 关掉之后晚到的重判结果不会把服务端起回来(代校验)
    @Test func aLateReevaluationAfterStopStartsNothing() async throws {
        defer { TestSupport.cleanup(dir) }
        let box = ProbeBox(Facts.tailscaleOnLoopback())
        let gate = Gate()
        let bridge = makeBridge(host: nil, probe: box.probe)

        // 先被挡(blocked),再让重判挂到闸门上,期间关掉,然后放行重判
        box.set(Facts.empty())
        await bridge.setListening(true)
        guard case .blocked = bridge.status.phase else {
            Issue.record("没有可连地址应是 .blocked,实际 \(bridge.status.phase)")
            return
        }
        box.holdNext(with: gate)
        let late = Task { await bridge.addressesChanged() }
        #expect(await TestWaits.untilOnMain(within: .seconds(5)) { box.probeReachedGate })
        await bridge.setListening(false)
        #expect(bridge.status == .off)
        box.set(Facts.tailscaleOnLoopback())  // 放行后拿到的是「网络回来了」的新事实:实现若没代校验就会把服务端起回来
        await gate.open()
        await TestWaits.value(late, within: .seconds(5))
        #expect(bridge.status == .off)
        #expect(bridge.status.listeners.isEmpty)
        #expect(bridge.status.peers.isEmpty)
    }
}

/// 测试里可拨的「现在」:注入给 RemoteBridge 的 `now`
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(interval)
        lock.unlock()
    }

    var read: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

/// 注入的 probe 的盒:事实可换,可让下一次 probe 挂进闸门(给代校验的测试编排顺序用)
final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var facts: ListenFacts
    private var heldGate: Gate?
    private var reached = false

    init(_ facts: ListenFacts) {
        self.facts = facts
    }

    func set(_ facts: ListenFacts) {
        lock.lock()
        self.facts = facts
        lock.unlock()
    }

    /// 下一次 probe 先挂进 `gate`,open 了才走
    func holdNext(with gate: Gate) {
        lock.lock()
        heldGate = gate
        reached = false
        lock.unlock()
    }

    var probeReachedGate: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reached
    }

    var probe: @Sendable () async -> ListenFacts {
        { [weak self] in
            guard let self else { return Facts.empty() }
            let held = self.takeGate()
            if let held { await held.wait() }
            return self.currentFacts()
        }
    }

    /// 以下都是同步小函数:NSLock 不能在异步上下文里直接 lock
    private func takeGate() -> Gate? {
        lock.lock()
        let held = heldGate
        heldGate = nil
        reached = true
        lock.unlock()
        return held
    }

    private func currentFacts() -> ListenFacts {
        lock.lock()
        defer { lock.unlock() }
        return facts
    }
}

/// 用裸 socket 占住 127.0.0.1 上的一个空闲端口(bind + listen,不 accept),
/// 让被测服务端在那个端口上起不来;`release` 松开。
enum PortOccupier {
    static func occupyFreeLoopbackPort() throws -> (port: Int, release: @Sendable () -> Void) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw TokenStoreError(message: "占口用 socket 起不来: errno \(errno)")
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // 内核挑一个空闲的
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let bound = withUnsafePointer(to: &addr) { pointer in
            bind(fd, UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr.self), socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw TokenStoreError(message: "占口失败: errno \(errno)")
        }
        var boundAddr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddr) { pointer in
            getsockname(
                fd, UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: sockaddr.self), &length)
        }
        guard named == 0 else {
            close(fd)
            throw TokenStoreError(message: "占口后读不到端口: errno \(errno)")
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        return (port, { close(fd) })
    }
}

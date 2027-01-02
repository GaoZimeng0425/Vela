import Foundation
import GRPCCore

/// 手机遥控的 Mac 端:监听、鉴权、准入、令牌、配对码、连着的手机,全在这里(ADR-0036 第 3.1 节)。
/// 组装根只认 `RemoteServing`,以后各步往服务清单里加服务(构造参数 `extraServices`)。
///
/// 状态机(照 herdr BridgeRuntime 的 generation 机制):「想开」记在 `wantsListening`;
/// 每次「开→关 / 关→开」与换令牌重起都把 `generation` 加一,在途的起 / 重听回来时凭它认出自己
/// 已经过时——不能出现关掉之后又被晚到的重听起回来。网络一变经 `Coalescer` 节流重判一次方案,
/// 监听期间 watcher 一直留着(方案判空时状态 `.blocked`,旧服务端继续听,等下一次变化)。
@MainActor
public final class RemoteBridge: RemoteServing {
    // MARK: - 现在的状态

    public private(set) var status: RemoteStatus = .off
    public var onStatusChange: (@MainActor (RemoteStatus) -> Void)?

    // MARK: - 注入的配置

    private let version: AppVersion
    private let tokens: any PairingTokenStoring
    /// 全部监听地址共用;0 = 内核随机(测试用)
    private let port: Int
    /// nil = 自动判定;`127.0.0.1` / `localhost` = 只监听回环(测试靠它)
    private let host: String?
    private let deviceName: String
    /// `tailscale whois` / `tailscale ip` 用的二进制;自动解析时 PATH 很短的 GUI 进程先在常规位置找
    private let tailscaleBinary: String
    private let tailnetUser: String?
    private let now: @Sendable () -> Date
    /// 监听期间清一遍「连着的手机」清单的间隔(没有新调用进来时,过了线的也要掉下去)
    private let sweepInterval: Duration
    /// 监听事实的注入口(测试不给它碰真网卡)
    private let probe: @Sendable () async -> ListenFacts
    /// 以后各步往服务清单里加服务的口子;每次起服务端时算一遍
    private let extraServices: @Sendable () -> [any RegistrableRPCService]

    // MARK: - 运行时

    /// 用户想开(默认不监听)。开着的时候 watcher 一直在,网络一变就重判一次
    private var wantsListening = false
    /// 停与在途的起 / 重听之间的代校验:关掉、换令牌重起各加一
    private var generation = 0
    /// 每个可连地址一个服务端
    private var endpoints: [RemoteEndpoint] = []
    /// 当前按哪个方案在听(重判时比较方案有没有变);blocked 时旧服务端还在,它不清
    private var currentPlan: ListenPlan?
    private var addressWatcher: NetworkAddressWatcher?
    /// 连着的手机清单的清扫任务;只在想开的时候跑
    private var sweepTask: Task<Void, Never>?
    /// 上一次报出去的状态里算作「连着」的手机;清扫时拿它比,有手机翻了才再报
    private var connectedWhenReported: Set<String> = []
    /// 地址变化的通知一次只判一件:判的时候(跑 tailscale 子进程、起服务端)又来了通知,合并成「判完再判一遍」
    private let addressChanges = Coalescer()
    /// 读进内存的令牌(监听期间用,关掉就清);存着的那份在 `tokens`。一变就告诉各服务现在认哪份配对
    private var token: String? {
        didSet {
            let pairing = token.map { RemoteCaller.pairing(of: $0) }
            for case let service as any RemoteServiceLifecycle in extraServices() { service.pairingChanged(to: pairing) }
        }
    }

    public init(
        version: AppVersion,
        tokens: any PairingTokenStoring,
        port: Int = 7791,
        host: String? = nil,
        deviceName: String,
        tailscaleBinary: String? = nil,
        tailnetUser: String? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        sweepInterval: Duration = .seconds(30),
        probe: (@Sendable () async -> ListenFacts)? = nil,
        extraServices: @escaping @Sendable () -> [any RegistrableRPCService] = { [] }
    ) {
        self.version = version
        self.tokens = tokens
        self.port = port
        self.host = host
        self.deviceName = deviceName
        self.tailnetUser = tailnetUser
        self.now = now
        self.sweepInterval = sweepInterval
        self.probe = probe ?? Self.standardProbe
        self.extraServices = extraServices
        self.tailscaleBinary =
            tailscaleBinary
                ?? BridgeBinary.resolveBinary(
                    "tailscale", extra: ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"])
    }

    // MARK: - RemoteServing

    /// 打开监听。幂等。令牌没有就在这一刻生成(默认不监听,所以不开监听不落令牌文件);
    /// 判不出方案、起不了服务端都是 `.blocked(原因)`,网络一变(watcher 还在)会再试。
    public func setListening(_ listening: Bool) async {
        if listening {
            guard !wantsListening else { return } // 幂等
            wantsListening = true
            generation += 1
            await applyPlan(from: [], generation: generation)
            // watcher 与清扫只要想开就留着(blocked 也在内):网络一变就重判一次,不用用户再动开关。
            // 期间被关了的话关闭方已经把它停了
            guard wantsListening else { return }
            startAddressWatcher()
            startSweeping()
        } else {
            guard wantsListening else { return } // 幂等
            wantsListening = false
            generation += 1
            addressWatcher?.stop()
            addressWatcher = nil
            sweepTask?.cancel()
            sweepTask = nil
            currentPlan = nil
            token = nil
            endpoints.forEach { $0.stop() }
            endpoints = []
            setStatus(.off) // peers 清空
        }
    }

    /// 换令牌:生成新的存好(存不了抛错、状态不变),旧的配对全部作废;
    /// 正在监听就带着新令牌把服务端重起一遍(先全停再全起),`peers` 清空。
    /// 在听的地址不动:重起前后听的是同一批地址,清了页面会闪一下「监听中但没有地址」。
    public func rotateToken() async throws {
        let newToken = try tokens.replaceToken()
        token = newToken
        generation += 1
        var cleared = status
        cleared.peers = []
        setStatus(cleared)
        guard wantsListening else { return }
        endpoints.forEach { $0.stop() }
        endpoints = []
        await applyPlan(from: [], generation: generation)
    }

    /// 配对码:监听着且至少一个地址才有;`host` 是方案里第一个地址,`hosts` 是全部 `ip:port` 按优先级
    public func pairingCode() -> RemotePairingCode? {
        guard wantsListening, case .listening = status.phase,
              let plan = currentPlan, let planHost = plan.host
        else { return nil }
        let boundPort = endpoints.first(where: { NetPolicy.sameAddress($0.host, planHost) })?.server.port ?? port
        let hosts = plan.hosts.map { "\($0):\(boundPort)" }
        guard let token else { return nil }
        let payload = PairPayload(
            host: planHost, port: boundPort, token: token, name: deviceName,
            hosts: hosts.count > 1 ? hosts : nil)
        guard let json = try? payload.jsonString() else { return nil }
        return RemotePairingCode(payload: json, hosts: hosts)
    }

    // MARK: - 监听跟着网走

    /// 网卡的 IPv4 地址变了:重判监听方案(经 ``addressChanges``,同一时刻只有一件在判)。
    /// watcher 的回调跳回主线程后走这里;测试也直接调它,不靠真改网络。
    /// 方案换了就 relisten(先起缺的再停多的);方案判空(比如 Wi-Fi 断了)状态变 `.blocked`,
    /// 旧服务端继续听、等下一次网络变化;新地址起不来时旧的不动、这一轮新起的全停。
    func addressesChanged() async {
        guard wantsListening else { return }
        await applyPlan(from: endpoints, generation: generation)
    }

    /// 判方案并把监听跟上。`gen` 是调用时的代,凡 await 回来先对一遍,对不上就放手——
    /// 这一段里被关掉(或换了令牌重起)的话,这一轮的成果全部作废。
    private func applyPlan(from old: [RemoteEndpoint], generation gen: Int) async {
        switch await resolvePlan() {
        case .failure(let refusal):
            guard gen == generation else { return }
            // 方案判空:状态 blocked,旧服务端继续听(old 里的还在 endpoints),等下一次网络变化
            setStatus(RemoteStatus(phase: .blocked(refusal.message), listeners: [], peers: status.peers))
            return
        case .success(let plan):
            guard gen == generation else { return }
            // 方案没变、正在听着:不用动
            if !old.isEmpty, plan == currentPlan, case .listening = status.phase { return }
            let token: String
            do {
                token = try tokens.ensureToken()
                self.token = token
            } catch {
                guard gen == generation else { return }
                setStatus(
                    RemoteStatus(
                        phase: .blocked("令牌读不出或存不了,没法监听:\(error)"), listeners: [], peers: status.peers))
                return
            }
            guard gen == generation else { return }
            do {
                let next = try await relisten(from: old, on: plan.hosts) { host in
                    try await self.buildServer(plan: plan, host: host, token: token, generation: gen)
                }
                // 等它起来的这一会儿被停了(或重新开始了):这一轮新起的不要了
                guard gen == generation, wantsListening else {
                    next.filter { endpoint in !old.contains { $0 === endpoint } }.forEach { $0.stop() }
                    return
                }
                endpoints = next
                currentPlan = plan
                setStatus(listeningStatus(plan: plan))
            } catch {
                guard gen == generation, wantsListening else { return }
                // 新的没起来,旧的不动(还在 endpoints 里);一个都没在听才算 blocked
                if old.isEmpty, endpoints.isEmpty {
                    setStatus(
                        RemoteStatus(
                            phase: .blocked("遥控服务端起不来:\(error)"), listeners: [], peers: status.peers))
                }
            }
        }
    }

    /// 正在监听的状态:`listeners` 按方案顺序,每个地址带着它在哪种网上
    private func listeningStatus(plan: ListenPlan) -> RemoteStatus {
        let boundPort =
            plan.host.flatMap { planHost in
                endpoints.first(where: { NetPolicy.sameAddress($0.host, planHost) })?.server.port
            } ?? port
        let listeners = plan.bindings.map {
            RemoteListener(address: $0.host, port: boundPort, network: $0.network)
        }
        return RemoteStatus(phase: .listening, listeners: listeners, peers: status.peers)
    }

    /// 现读一遍本机的网络事实(测试注入 probe,默认跑 `tailscale ip -4` + getifaddrs + 默认网卡)
    private func resolvePlan() async -> Result<ListenPlan, ListenRefusal> {
        let facts = await probe()
        return ListenPlan.resolve(configured: host, facts)
    }

    /// 地址变化的 watcher:回调在 watcher 自己的队列上,跳回主线程后经 Coalescer 节流。
    /// 监听期间一直留着;关掉监听时停。
    private func startAddressWatcher() {
        addressWatcher?.stop()
        let changes = addressChanges
        let watcher = NetworkAddressWatcher { [weak self] in
            Task { @MainActor in
                await changes.run { [weak self] in await self?.addressesChanged() }
            }
        }
        watcher.start()
        addressWatcher = watcher
    }

    // MARK: - 连着的手机

    /// 每次通过鉴权的调用记一笔(来源地址、所在网络、时刻),最近一次在前;
    /// 超过 `RemotePeer.rememberedWindow` 没调用的从清单里去掉。
    /// 在途的调用回到主线程时先对代:清单已随停机或换令牌清空的话,这笔不记。
    private func recordPeer(address canonicalIP: String, network: RemoteNetwork, generation gen: Int) {
        guard gen == generation, wantsListening else { return }
        let at = now()
        var peers = status.peers.filter { at.timeIntervalSince($0.lastCall) < RemotePeer.rememberedWindow }
        peers.removeAll { $0.address == canonicalIP && $0.network == network }
        peers.insert(RemotePeer(address: canonicalIP, network: network, lastCall: at), at: 0)
        var updated = status
        updated.peers = peers
        setStatus(updated)
    }

    /// 监听期间每隔 `sweepInterval` 清一遍清单:手机断了之后不会再有调用进来替它掉线,
    /// 没有这一笔「连着」会一直挂着。关掉监听时停。
    private func startSweeping() {
        sweepTask?.cancel()
        let interval = sweepInterval
        sweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.sweepPeers()
            }
        }
    }

    /// 这么久没调用的手机去掉;有手机从「连着」翻成「最近调用」、或清单有增减,就再报一次状态
    /// (页面按报上来的状态改字)。什么都没变不报,配对二维码不白重画
    private func sweepPeers() {
        guard wantsListening else { return }
        let at = now()
        let kept = status.peers.filter { at.timeIntervalSince($0.lastCall) < RemotePeer.rememberedWindow }
        let connected = Set(kept.filter { $0.isConnected(at: at) }.map(\.id))
        guard kept != status.peers || connected != connectedWhenReported else { return }
        status.peers = kept
        setStatus(status)
    }

    // MARK: - 起服务端

    /// 同一套配置,在每个要监听的地址上各起一个服务端(非隔离:serve 的闭包在并发上下文里跑,
    /// 只读注入的常量)。鉴权跟着这个地址所在的网走:Tailscale 另有 whois;飞连与局域网只认「令牌对 + 来源在私网网段」;
    /// 回环只认本机来源。
    private nonisolated func buildServer(
        plan: ListenPlan, host: String, token: String, generation gen: Int
    ) async throws -> RemoteServer {
        let recordedNetwork = plan.network(of: host) ?? .loopback // 不在方案里的地址按最严的档配,只放行本机
        var peerVerify: (@Sendable (String) async throws -> Bool)?
        if recordedNetwork == .tailscale {
            let whois = WhoisVerifier(command: [tailscaleBinary, "whois"], expectedUser: tailnetUser)
            peerVerify = { ip in try await whois.verify(ip: ip) }
        }
        let auth = AuthServerInterceptor.Config(
            token: token,
            admission: recordedNetwork.admission,
            peerVerify: peerVerify,
            onAuthenticated: { [weak self] ip in
                Task { @MainActor [weak self] in
                    self?.recordPeer(address: ip, network: recordedNetwork, generation: gen)
                }
            })
        let services: [any RegistrableRPCService] = {
            var services: [any RegistrableRPCService] = [RemoteMetaService(version: version)]
            services.append(contentsOf: extraServices())
            return services
        }()
        return try await RemoteServer.start(host: host, port: port, services: services, auth: auth)
    }

    // MARK: - 内部

    /// 状态变了报一次(本类在主线程上,满足「主线程」的要求);记下这一报里谁算连着
    private func setStatus(_ new: RemoteStatus) {
        status = new
        connectedWhenReported = Set(new.connectedPeers(at: now()).map(\.id))
        onStatusChange?(status)
    }

    /// 默认探头:现读一遍(herdr `ListenFacts.probe` 的默认形状)
    private static let standardProbe = BridgeBinary.standardProbe
}

/// 不进类隔离的辅助(探头与二进制解析在 @Sendable 上下文里用)。
/// GUI 进程的 PATH 很短(launchd):先按字面名在常规位置找绝对路径,
/// 找不到就退回字面名(子进程跑不起来时按「没有 Tailscale」处理)。
enum BridgeBinary {
    static let standardProbe: @Sendable () async -> ListenFacts = {
        let binary = resolveBinary("tailscale", extra: ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"])
        return await ListenFacts.probe { try await tailscaleIPv4(binary: binary) }
    }

    static func resolveBinary(_ name: String, extra: [String]) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = extra + ["\(home)/.local/bin/\(name)"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/\(name)" }
        }
        for candidate in candidates
            where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return name
    }
}

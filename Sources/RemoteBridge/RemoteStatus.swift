import Foundation

/// 手机遥控的 Mac 端现在怎么样(ADR-0036 第 3.7 节「手机」页要显示的全部):
/// 听没听、在哪些地址上听、有哪些手机调过用。纯值,组装根与设置页只读它;写它的是 `RemoteBridge` 一个
public struct RemoteStatus: Sendable, Equatable {
    /// 没在监听、正在监听、想听但听不了
    public var phase: RemotePhase
    /// 正在监听的地址;没在监听是空的
    public var listeners: [RemoteListener]
    /// 本次监听期间调过用的手机(按来源地址),最近一次在前
    public var peers: [RemotePeer]

    public init(phase: RemotePhase, listeners: [RemoteListener] = [], peers: [RemotePeer] = []) {
        self.phase = phase
        self.listeners = listeners
        self.peers = peers
    }

    /// 默认:没在监听
    public static let off = RemoteStatus(phase: .off)

    /// 现在连着的手机:最近 `RemotePeer.connectedWindow` 之内调过用
    public func connectedPeers(at now: Date = Date()) -> [RemotePeer] {
        peers.filter { $0.isConnected(at: now) }
    }
}

public enum RemotePhase: Sendable, Equatable {
    /// 没在监听(默认;ADR-0036 第 1 节第 9 条)
    case off
    /// 正在监听,地址见 `RemoteStatus.listeners`
    case listening
    /// 用户打开了,但这会儿听不了(本机没有可连的地址、端口被占…),括号里是给人看的原因。
    /// 网络一变会再试,不用用户再动开关
    case blocked(String)
}

/// 监听所在的那种网络,也是来源准入的档:同一种网络一个规矩(ADR-0036 第 3.6 节)。
/// 「手机」页上「在听的地址」与「连着的手机」写的也是它
public enum RemoteNetwork: String, Sendable, CaseIterable, Equatable {
    /// Tailscale:网段对得上还要过 `tailscale whois`
    case tailscale
    /// 飞连隧道(接口名 `utun` 上的私网地址)
    case feilian
    /// 局域网;与飞连同一个准入档(令牌对 + 来源在私网网段)
    case lan
    /// 本机回环:只有写死了回环监听地址时才在这上面听(本机自测),只放行本机来源
    case loopback

    /// 给人看的名字
    public var title: String {
        switch self {
        case .tailscale: "Tailscale"
        case .feilian: "飞连"
        case .lan: "局域网"
        case .loopback: "本机"
        }
    }

    /// 「手机」页上「在听的地址」那几行用的:`地址`(网络)
    public func describes(address: String) -> String {
        "\(address)(\(title))"
    }
}

/// 一个正在监听的地址
public struct RemoteListener: Sendable, Equatable, Identifiable {
    public let address: String
    public let port: Int
    public let network: RemoteNetwork

    public init(address: String, port: Int, network: RemoteNetwork) {
        self.address = address
        self.port = port
        self.network = network
    }

    public var id: String { "\(network.rawValue):\(address):\(port)" }

    /// 配对码里写的那个地址
    public var hostAndPort: String { "\(address):\(port)" }
}

/// 一台调过用的手机。契约里没有报设备名的地方,按来源地址认
public struct RemotePeer: Sendable, Equatable, Identifiable {
    public let address: String
    public let network: RemoteNetwork
    /// 最近一次调用的时刻
    public let lastCall: Date

    public init(address: String, network: RemoteNetwork, lastCall: Date) {
        self.address = address
        self.network = network
        self.lastCall = lastCall
    }

    public var id: String { "\(network.rawValue):\(address)" }

    /// 这么久之内调过用就算连着:手机挂着的时候每 15 秒一个 keepalive,不会很久不调
    public static let connectedWindow: TimeInterval = 5 * 60

    /// 这么久没调用就从清单里去掉(只调过一次、早就断开的手机不一直占着清单)
    public static let rememberedWindow: TimeInterval = 30 * 60

    public func isConnected(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(lastCall) <= Self.connectedWindow
    }
}

/// 配对码(ADR-0036 第 2.1 节的机制):一行 JSON,手机扫码得到的就是它
public struct RemotePairingCode: Sendable, Equatable {
    /// 配对码原文
    public let payload: String
    /// 全部能连的地址 `ip:port`,按优先级排(Tailscale → 飞连 → 局域网);第一个就是配对码里的 `host`
    public let hosts: [String]

    public init(payload: String, hosts: [String]) {
        self.payload = payload
        self.hosts = hosts
    }
}

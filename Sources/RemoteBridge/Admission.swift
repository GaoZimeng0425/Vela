import Foundation

/// 谁能连进来:按来源地址判。监听的地址在哪种网上,就问那种网的准入(ADR-0036 第 3.6 节)。
public protocol Admission: Sendable {
    func admits(_ address: String) -> Bool
    /// 不放行时回给对方的说法(中文,放进 `not_admitted:` 后面)
    var rejection: String { get }
}

extension RemoteNetwork {

    /// 这种网的准入。加一种网 = 加一个实现 ``Admission`` 的类型,在这里登记一行;
    /// 每种网都有准入,没有「不按来源拦」的档
    public var admission: any Admission {
        switch self {
        case .tailscale: TailscaleNetwork()
        case .feilian, .lan: FeilianNetwork()
        case .loopback: LoopbackNetwork()
        }
    }
}

/// Tailscale 网络:放行 `100.64.0.0/10` 和 `fd7a:115c:a1e0::/48`,回环放行
public struct TailscaleNetwork: Admission {
    public init() {}

    public func admits(_ address: String) -> Bool {
        NetPolicy.isAllowed(address, trusted: trusts)
    }

    public var rejection: String { "只接受来自 Tailscale 网络的连接" }

    private func trusts(_ address: NetPolicy.Address) -> Bool {
        switch address {
        case .v4(let bytes): NetPolicy.isTailscaleV4(bytes)
        case .v6(let bytes): NetPolicy.isTailscaleV6(bytes)
        }
    }
}

/// 飞连与局域网共用的准入档:放行 IPv4 私网三段,回环放行。飞连分给设备的地址取在公司自己选的
/// 私网网段里,两台在同一个局域网里时也是这些网段;纯 IPv6 不是私网(飞连只分 IPv4),不信任。
public struct FeilianNetwork: Admission {
    public init() {}

    public func admits(_ address: String) -> Bool {
        NetPolicy.isAllowed(address, trusted: trusts)
    }

    public var rejection: String { "只接受来自飞连或局域网的连接" }

    private func trusts(_ address: NetPolicy.Address) -> Bool {
        if case .v4(let bytes) = address { return NetPolicy.isPrivateV4(bytes) }
        return false
    }
}

/// 本机回环上的监听(本机自测):只放行回环地址,别的一概不认
public struct LoopbackNetwork: Admission {
    public init() {}

    public func admits(_ address: String) -> Bool {
        NetPolicy.isLoopback(address)
    }

    public var rejection: String { "只接受来自本机的连接" }
}

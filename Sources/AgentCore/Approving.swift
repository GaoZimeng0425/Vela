import Foundation

// MARK: - 向用户请求放行

/// 用户对一张审批卡的回答。
public enum Approval: Sendable, Equatable {
    /// 用户点了拒绝
    case denied
    /// 放行:只这一次
    case allowed
    /// 本次一直同意
    case session
    /// 始终允许:写进清单,以后对得上的调用都不再问
    case always
    /// 用户说了新的话,撤下:这个调用没有执行,这一轮不停
    case withdrawn
    /// 超时或运行被停,不算拒绝
    case expired
    /// 卡上各类都已在别处同意:重新裁决
    case recheck
}

public struct ApprovalRequest: Sendable {
    /// 第一行问话,第二行起命令块
    public let reason: String
    /// 「本次一直同意」管什么
    public let conversationScope: String
    /// 「始终允许」管什么;nil = 卡上不出这个按钮
    public let alwaysScope: String?
    /// false 时不出「放行」(只问前台)
    public let offersOnce: Bool
    /// 点「放行」还会把一部分记到这场对话(合卡且含前台)
    public let onceAlsoRemembers: Bool
    /// 卡上每一类此刻是否都已同意
    public let covered: @Sendable () -> Bool

    public init(reason: String, conversationScope: String = "", alwaysScope: String? = nil, offersOnce: Bool = true,
                onceAlsoRemembers: Bool = false, covered: @escaping @Sendable () -> Bool = { false }) {
        self.reason = reason
        self.conversationScope = conversationScope
        self.alwaysScope = alwaysScope
        self.offersOnce = offersOnce
        self.onceAlsoRemembers = onceAlsoRemembers
        self.covered = covered
    }
}

/// 向用户请求放行(面板按钮实现)。
public protocol Approving: Sendable {
    func approve(_ request: ApprovalRequest) async -> Approval
}

/// 用户拒绝放行:中止整个任务(不是普通工具失败)。
public struct GateDenied: Error, Sendable, Equatable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

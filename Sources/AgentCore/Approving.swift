import Foundation

// MARK: - 向用户请求放行

/// 用户对一张审批卡的回答。
public enum Approval: Sendable, Equatable {
    /// 用户点了拒绝
    case denied
    /// 允许:只这一次(卡上含前台时,前台记到这场对话)
    case allowed
    /// 始终允许:写进清单,以后同类都不再问
    case always
    /// 挂卡之前插队格里已有没读的用户的话:不挂卡,这个调用没有执行,这一轮不停,接着读新话(卡挂出来之后不再因新话撤下,ADR-0060)
    case withdrawn
    /// 超时或运行被停,不算拒绝
    case expired
    /// 卡上各类都已在别处同意,或设置里改成了直接允许、不允许:重新裁决
    case recheck
}

public struct ApprovalRequest: Sendable {
    /// 第一行问话,第二行起命令块
    public let reason: String
    /// 「始终允许」管什么;nil = 高危,卡上不出这个按钮
    public let alwaysScope: String?
    /// 点「允许」还会把前台记到这场对话(卡上含前台)
    public let onceAlsoRemembers: Bool
    /// 卡是否不用再挂:清单、这场对话或设置里单独选的(直接允许、不允许)已经定下卡上每一件
    public let covered: @Sendable () -> Bool

    public init(reason: String, alwaysScope: String? = nil, onceAlsoRemembers: Bool = false,
                covered: @escaping @Sendable () -> Bool = { false }) {
        self.reason = reason
        self.alwaysScope = alwaysScope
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

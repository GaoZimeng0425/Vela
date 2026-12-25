import AgentCore

extension Approving {
    /// 单测里问一张只带问话(与「始终允许」范围)的卡
    func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval {
        await approve(ApprovalRequest(reason: reason, alwaysScope: alwaysRule?.scope))
    }
}

import AgentCore
import Combine
import Session
import StatusSurface

/// 有审批在等时让读屏念一句(苹果规范 voiceover.md › Navigation);只播报,不动焦点。
/// 按请求编号认:浮窗、审批卡、任务卡同时出,几件之间来回切,同一件也只念一次
@MainActor
final class ApprovalAnnouncer {
    /// 上一份里挂着的那些:编号不复用,答掉的不必再记
    private var waiting: Set<String> = []
    private var watching: AnyCancellable?

    init(approvals: TaskCardApprover, announce: @escaping @MainActor (String) -> Void) {
        watching = approvals.$pending.sink { [weak self] pending in
            guard let self else { return }
            let fresh = pending.filter { !self.waiting.contains($0.requestID) }
            waiting = Set(pending.map(\.requestID))
            fresh.forEach { announce(Self.text(for: $0)) }
        }
    }

    /// 命令只念第一行:整条可能有几十行,念完太久;要看全在卡上看
    private static func text(for request: TaskCardApprover.Pending) -> String {
        let reason = GateReason(request.reason)
        // 命令块后面接着脚本里踩中的行,不算命令的
        let all = reason.command?.split(separator: "\n") ?? []
        let lines = all.prefix { !$0.hasPrefix(ScriptRule.hitsHeader) }
        return "待放行:\(reason.question)\(lines.first ?? "")" + (lines.count > 1 ? ",命令共 \(lines.count) 行" : "")
    }
}

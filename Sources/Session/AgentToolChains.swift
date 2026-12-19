import AgentCore
import Foundation
import SessionCore

// MARK: - 两类 Agent 的执行器链共用的小零件(ADR-0037:同一种引擎、同一条链的形状)

/// 门控裁决追加进会话日志(ADR-0033 第 11.3 节):干活 Agent 的每次运行与主 Agent 的这一轮用同一个写法。
/// 载荷的形状与转换器给旧数据写的一致;日志的锁自己管并发
enum GateRecording {
    static func append(_ decision: GateDecision, to session: SessionLog) {
        guard let payload = try? JSONDecoder().decode(SessionCore.JSONValue.self, from: JSONEncoder().encode(decision)) else { return }
        do {
            try session.append(.plugin(PluginRecord(type: VelaRecordType.gate.rawValue, data: payload)))
        } catch {
            DebugLog.write("门控裁决没记进会话:\(error)")
        }
    }
}

/// 目录每次现读、调用走另一条链:模型看到的工具清单跟着 `catalog` 变(主 Agent 派活那几条定义会随重新加载换),
/// 调用走 `chain`——门控那层的目录是建链时拍的快照,不能拿它当目录
struct LiveCatalog: ToolExecuting {
    let catalog: any ToolExecuting
    let chain: any ToolExecuting

    var specs: [ToolSpec] { catalog.specs }

    func execute(_ call: ToolCall) async throws -> ToolResult { try await chain.execute(call) }
}

/// 没接放行中心时的放行:一律拒绝——要放行的调用不因为「忘了接」就直通
struct DenyApproval: Approving {
    func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval { .denied }
}

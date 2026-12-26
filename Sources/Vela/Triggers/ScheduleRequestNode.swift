import EventCore
import Foundation
import Session

/// EventHub 上的定时节点(ADR-0046):节点 id 就是定时入口那个 `schedule`,收 `scheduling.*` 请求,
/// 没做成的回一条 `scheduling.failed`。成功不另发事件。
struct ScheduleRequestNode: EventNode {
    var id: String { TriggerConfig.scheduleEntry }
    /// 启动界线:不大于它的是上次进程收下没处理完的,接着处理,按重投认
    let startupBoundary: Int
    /// 改配置文件并换给定时源:nil = 做成了,否则是原因
    let perform: @Sendable (ScheduleRequest, _ redelivered: Bool) async -> String?

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        guard event.type.hasPrefix("scheduling.") else {
            throw WorkerDeliveryRejected(description: "定时节点不收「\(event.type)」")
        }
        let failure: String? = switch ScheduleRequest.decode(type: event.type, body: event.body) {
        case .success(let request): await perform(request, event.seq <= startupBoundary)
        case .failure(let refusal): refusal.reason
        }
        guard let failure else { return }
        DebugLog.write("定时请求 \(event.type)(\(event.subject ?? "?"))没做成:\(failure)")
        if await emit.submit(ScheduleRequest.failure(for: event, reason: failure)) == .refused {
            throw WorkerDeliveryRejected(description: "定时请求没做成,失败也没能记下:\(failure)")
        }
    }
}

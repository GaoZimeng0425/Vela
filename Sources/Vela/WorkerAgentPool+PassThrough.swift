import EventCore
import Session

/// 直通来的 webhook.* / schedule.* 套成一件任务(ADR-0024 4.10)
extension WorkerAgentPool {
    /// 直通任务事件里资料段的字段名(看板不读它)。
    /// 不变式:写入方必须先用 EventInputLabel.escape 转义(EntryEventText.passThroughMaterial 已做),
    /// 否则外来正文能在干活 Agent 的开场里伪造出〔…〕标签行与资料段起头行
    static let materialField = "material"

    /// 直通任务的任务号:入口事件的序号 + 干活 Agent 类型——同一条入口直通给几种干活 Agent 就是几件任务,
    /// 各自建卡、各自结果、重启时各自补失败;同一条入口对同一种干活 Agent 只套出一件(重交时 hub 按 id 去重)
    static func passThroughTaskID(_ entry: SubscriberEvent, kind: String) -> String {
        "ev-\(entry.seq)-\(kind)"
    }

    /// 直通(ADR-0024 4.10):用户表把 webhook.* / schedule.* 直接路由给这种干活 Agent 时,套成一条 task.<kind>
    /// 经本节点的产出句柄交回——说明取自配置(看板卡上显示它),外来正文只进资料段;之后看板建卡、本节点接活,
    /// 与主 Agent 派的活走同一条路(路由规则 8 保证这条 task.<kind> 能回到本节点与看板)。
    /// 等 hub 收下(或说重复)再返回:返回之后这条入口投递才记「已处理」。
    /// 先查日志:这条入口已经套出过这件任务(上次交进了日志、投递却没来得及记完)就不再交,也不报「未处理」。
    /// 已知限制:查日志出错时 eventsUnderRoot 返回空,重启时这条会多报一行「未处理」(不影响任务本身)
    /// 上次进程留下、还待取的:不自动跑,交给 onDiscardedEntry 上屏「未处理」,投递记出错
    func passThrough(_ event: SubscriberEvent, emit: EmitHandle, node: String) async throws {
        let taskID = Self.passThroughTaskID(event, kind: node)
        let logged = await eventsUnderRoot(event.rootSeq)
        if logged.contains(where: { $0.type == "task.\(node)" && $0.subject == taskID }) { return }
        guard event.seq > startupBoundary else {
            onDiscardedEntry?(event)
            throw WorkerDeliveryRejected.discardedOnRestart
        }
        guard runners[node] != nil else { throw WorkerDeliveryRejected(description: "没有 \(node) 这种干活 Agent,直通不了") }
        guard let instruction = EntryEventText.instruction(event) else {
            throw WorkerDeliveryRejected(description: "「\(event.type)」的正文没有 instruction,直通不了")
        }
        guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else {
            throw WorkerDeliveryRejected(description: "直通任务号 \(taskID) 写法不合格,直通不了")
        }
        let dispatch = SourceEvent(
            id: taskID, type: "task.\(node)", subject: taskID, summary: EntryEventText.title(event),
            body: .object(["instruction": .string(instruction),
                           Self.materialField: .string(EntryEventText.passThroughMaterial(event))]))
        // 重复 = 早就交进去了,按成功
        guard await emit.submit(dispatch) != .refused else {
            throw WorkerDeliveryRejected(description: "直通的 task.\(node) 没交进事件日志(路由表没声明 \(node) 产出它,或日志库写不进)")
        }
    }
}

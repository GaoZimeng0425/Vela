import AgentCore
import Combine
import Foundation
import StatusSurface

/// 干活 Agent 的放行挂在各自的任务名下(ADR-0024 4.2 第 6 条;修订 ADR-0008):多个任务可以同时各等各的。
/// 按钮在对话窗口里出在盖住输入卡片的审批卡上,一次一张、最早的在前(ADR-0021 第 13 条),任务面板里出在各自的任务卡上;
/// 等 30 分钟(取 ADR-0017 挂起队列的默认值)没人点按拒绝收尾,这个任务失败。
/// 同时只有一件在等时,状态浮窗也出按钮(语音用户不必开窗口),时限同卡片。
/// 运行被停止(卡片停止按钮、停止任务)时,它在等的放行立即以拒绝返回,不白挂。
/// 同一件任务里并发的多个放行请求(不同文件夹的图一起读,ADR-0026 第 7 节):按先后排队——一次只挂一张,
/// 前一张处理完(放行 / 拒绝 / 超时 / 停止)再挂下一张,时限从挂出来的那一刻起算;
/// 排着的也计入在等的件数(`waitingCount`),遇到运行停止立即以拒绝返回。
/// 两类 Agent 的放行都走这里(原来主 Agent 浮窗上的 30 秒放行早已退役)。
/// 主 Agent 自己动手要放行的(跑命令、MCP 工具等,ADR-0037 第 5 条):挂在主 Agent 名下(id 同它那份配置),
/// 同样出在审批卡上,恰好一件在等时浮窗照旧出按钮;等过时限按拒绝收尾,这一轮停。
/// 「始终允许」(ADR-0025):规则说得清范围的,卡上与浮窗上多一个按钮;它也算放行,只是回答里带一句「始终」,
/// 清单由执行器去写(它拿着权限设置)。这条规则说不清范围的(组合写法的命令等)不出这个按钮。
/// 按请求编号寻址(ADR-0036 第 3.5 节):每挂一张卡发一个编号(UUID,小写),回答、推给手机都按编号,
/// Mac 的审批卡与任务卡、状态浮窗与各台手机先到者生效;每张挂出的卡结束(答了、超时、运行被停、撤下)带结局推一次。
@MainActor
public final class TaskCardApprover: ObservableObject {
    /// 一件在等放行的请求(挂出去的那张卡;`id` 是请求编号)
    public struct Pending: Sendable, Equatable, Identifiable {
        /// 请求编号:本次启动内与跨启动都不复用,客户端(手机)只原样交回
        public let requestID: String
        /// 挂在哪件任务(或主 Agent)名下
        public let taskID: String
        /// 放行说明(规则表给的,如「执行命令?…」;第一行是问的话,第二行起是命令块)
        public let reason: String
        /// 这条规则「始终允许」之后管什么;nil = 这条规则不能始终允许,卡上不出这个按钮
        public let alwaysScope: String?
        /// 「本次一直同意」管什么
        public let conversationScope: String
        /// false = 不出「放行」(只问前台)
        public let offersOnce: Bool
        /// true = 点「放行」还会把一部分记到这场对话
        public let onceAlsoRemembers: Bool
        /// 挂出来的时刻
        public let createdAt: Date
        /// 到这一刻没人答就按拒绝收尾(挂出后一个时限)
        public let deadline: Date
        public var id: String { requestID }
    }

    /// 在哪儿答的(先到者生效时记进结局)
    public enum AnswerOrigin: Sendable, Equatable {
        /// Mac 的审批卡、任务卡或状态浮窗
        case mac
        /// 手机(哪一台都算)
        case phone
    }

    /// 一张挂出的卡怎么收的场(每张卡结束时经 `onSettled` 推出来一次,不多不少)
    public enum Outcome: Sendable, Equatable {
        /// 有人答了(哪边答的都算)
        case answered(Approval, from: AnswerOrigin)
        /// 过了时限没人答
        case timedOut
        /// 运行被停止或结束而请求还挂着
        case runStopped
        /// 卡上各类都已在别处同意,收掉重新裁决
        case covered
        /// 等的时候用户说了新的话,撤下,没有执行
        case withdrawn
    }

    /// 按编号答一次的结果
    public enum AnswerResult: Sendable, Equatable {
        /// 生效
        case answered
        /// 编号不认识或请求已结束(再答不生效)
        case notPending
        /// 答的是「始终允许」而这张卡没有可记的范围;请求仍挂着
        case alwaysNotOffered
    }

    /// 一件任务排着的放行请求:卡上只挂当前这一张,其余在这里按先后排
    private final class Request {
        let id: String
        let ask: ApprovalRequest
        let continuation: CheckedContinuation<Approval, Never>
        /// 挂出来的那张才有;超时定时按它认
        var timer: Task<Void, Never>?

        init(id: String, ask: ApprovalRequest, continuation: CheckedContinuation<Approval, Never>) {
            self.id = id
            self.ask = ask
            self.continuation = continuation
        }
    }

    /// 在等放行的请求,按挂出的先后(每件任务至多一张:同一件任务的并发请求在内部排队)
    @Published public private(set) var pending: [Pending] = []

    /// 一共几件在等:挂出来的,加上同一件任务里排着、还没挂出来的
    public var waitingCount: Int { pending.count + queues.values.reduce(0) { $0 + $1.count } }

    /// 组装根的回调(主线程):挂出一张卡 / 一张卡有了结局。没流要推就不设
    public var onPending: (@MainActor (Pending) -> Void)?
    public var onSettled: (@MainActor (Pending, Outcome) -> Void)?

    private let timeout: Duration
    private let status: (any StatusPresenting)?
    private let makeRequestID: () -> String
    /// 等过一个时限(单测换成由测试说到点)
    private let sleep: @Sendable (Duration) async throws -> Void
    /// 挂出来的那张(卡上与浮窗上的),按任务
    private var shown: [String: Request] = [:]
    /// 排着的(还没挂出来),按任务、按先后。变了也要通知界面:审批卡上写着还有几件在等
    @Published private var queues: [String: [Request]] = [:]
    /// 等过时限按拒绝收尾的任务(运行器收尾时取走,写进失败说明)
    private var timedOut: Set<String> = []
    /// 浮窗上正显示着放行(按钮或「去卡上处理」的提示):归 0 时由这里收起
    private var panelShowsApprovals = false

    /// status:给了就在恰好一件在等时让浮窗也出按钮;nil = 只在卡上(单测)。
    /// makeRequestID:编号怎么生成(单测拨成固定的;缺省 UUID 小写)。sleep:怎么等过时限(单测不看墙钟)
    public init(timeout: Duration = .seconds(1_800), status: (any StatusPresenting)? = nil,
                makeRequestID: @escaping () -> String = { UUID().uuidString.lowercased() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.timeout = timeout
        self.status = status
        self.makeRequestID = makeRequestID
        self.sleep = sleep
    }

    /// 一次运行用的放行实现:onPending 在开始等时、onSettled 在等完时(放行了 true / 拒绝·超时·停止 false)回调,
    /// 运行器据此发「进入 / 离开等放行」的进度事件。
    /// yields:挂卡之前问一句此刻该不该让开(用户有话在等着读);该让就按撤下返回、不挂卡。只有主 Agent 给
    public func approver(
        for taskID: String,
        yields: @escaping @MainActor () -> Bool = { false },
        onPending: @escaping @MainActor () -> Void = {},
        onSettled: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> any Approving {
        TaskApproval(center: self, taskID: taskID, yields: yields, onPending: onPending, onSettled: onSettled)
    }

    /// 按请求编号答一次(Mac 的卡、浮窗与各台手机都走这一个口,先到者生效):
    /// 请求已结束或编号不认识回 `.notPending`,不生效;「始终允许」而这张卡没有可记的范围回 `.alwaysNotOffered`,
    /// 请求仍挂着。
    @discardableResult
    public func answer(requestID: String, decision: Approval, from origin: AnswerOrigin) -> AnswerResult {
        guard let card = pending.first(where: { $0.requestID == requestID }) else { return .notPending }
        if decision == .always && card.alwaysScope == nil { return .alwaysNotOffered }
        settle(taskID: card.taskID, decision: decision, outcome: .answered(decision, from: origin))
        return .answered
    }

    /// 撤下这件任务挂出来的与排着的放行请求:用户有话要先读,那些动作不执行、这一轮不停。不记超时
    public func withdraw(taskID: String) {
        close(taskID, decision: .withdrawn, outcome: .withdrawn)
    }

    /// 别处同意过之后:挂着的与排着的里,各类都已同意的收掉,让它们重新裁决。记住的拒绝不触发
    public func recheckCovered() {
        for (taskID, queued) in queues {
            let covered = queued.filter { $0.ask.covered() }
            guard !covered.isEmpty else { continue }
            let rest = queued.filter { request in !covered.contains { $0 === request } }
            queues[taskID] = rest.isEmpty ? nil : rest
            covered.forEach { $0.continuation.resume(returning: .recheck) }
        }
        let shownCovered = shown.filter { $0.value.ask.covered() }.map(\.key)
        for taskID in shownCovered { settle(taskID: taskID, decision: .recheck, outcome: .covered) }
        if shownCovered.isEmpty { panelChanged() } // 浮窗上写着几件在等
    }

    /// 这件任务上一次放行是不是等过时限、按拒绝收尾的(取走即清)
    public func takeTimedOut(taskID: String) -> Bool {
        timedOut.remove(taskID) != nil
    }

    /// 等多久没人处理就按拒绝收尾(写失败说明用)
    public var timeoutDescription: String {
        let seconds = Int(timeout.components.seconds)
        return seconds >= 60 ? "\(seconds / 60) 分钟" : "\(seconds) 秒"
    }

    // MARK: - 私有

    fileprivate func ask(_ taskID: String, _ ask: ApprovalRequest,
                         yields: @MainActor () -> Bool) async -> Approval {
        // 问与挂卡之间没有 await:用户的话先到、模型的调用后到,也不会弹卡
        if yields() { return .withdrawn }
        // 执行器判完到这里之间别处点了同意:recheckCovered 已经过去了,挂出来就没人收
        if ask.covered() { return .recheck }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Approval, Never>) in
                let request = Request(id: makeRequestID(), ask: ask, continuation: continuation)
                if shown[taskID] == nil {
                    present(request, for: taskID) // 这件任务没有挂出来的:立刻挂出来
                } else {
                    queues[taskID, default: []].append(request) // 前一张还在卡上:排队,等它处理完再挂
                    if pending.count > 1 { panelChanged() } // 浮窗上正写着几件在等
                }
                if Task.isCancelled { flush(taskID) }
            }
        } onCancel: {
            // 运行停止:挂出来的与排着的一起以拒绝返回,不白等
            Task { @MainActor [weak self] in self?.flush(taskID) }
        }
    }

    /// 把一张挂出来:进卡上与浮窗,起超时定时,交组装根一份挂出的卡。卡上的挂出、截止时刻与定时都从这一刻起算
    private func present(_ request: Request, for taskID: String) {
        shown[taskID] = request
        let now = Date.now
        let card = Pending(requestID: request.id, taskID: taskID, reason: request.ask.reason,
                           alwaysScope: request.ask.alwaysScope, conversationScope: request.ask.conversationScope,
                           offersOnce: request.ask.offersOnce,
                           onceAlsoRemembers: request.ask.onceAlsoRemembers,
                           createdAt: now, deadline: now.addingTimeInterval(timeout / .seconds(1)))
        pending.append(card)
        request.timer = Task { [weak self, timeout, sleep] in
            try? await sleep(timeout)
            guard !Task.isCancelled, let self, self.shown[taskID] === request else { return }
            self.timedOut.insert(taskID)
            self.settle(taskID: taskID, decision: .expired, outcome: .timedOut)
        }
        onPending?(card)
        panelChanged()
    }

    /// 挂出来的那张有了结论:摘卡、还回答、带结局推一次,队列里还有就挂下一张
    private func settle(taskID: String, decision: Approval, outcome: Outcome) {
        guard let request = shown.removeValue(forKey: taskID) else { return }
        request.timer?.cancel()
        let card = pending.first(where: { $0.requestID == request.id })
        pending.removeAll { $0.taskID == taskID }
        request.continuation.resume(returning: decision)
        if let card { onSettled?(card, outcome) }
        if let next = queues[taskID]?.first {
            queues[taskID]?.removeFirst()
            present(next, for: taskID)
        } else {
            queues[taskID] = nil
            panelChanged()
        }
    }

    /// 运行停止 / 取消:这一件任务的挂出来的与排着的一起按过期返回;挂出的那张带 `.runStopped` 的结局
    private func flush(_ taskID: String) {
        close(taskID, decision: .expired, outcome: .runStopped)
    }

    /// 这件任务的挂出来的与排着的一起收掉:先清排着的,免得摘卡时又挂出下一张
    private func close(_ taskID: String, decision: Approval, outcome: Outcome) {
        let queued = queues.removeValue(forKey: taskID) ?? []
        for request in queued { request.continuation.resume(returning: decision) }
        settle(taskID: taskID, decision: decision, outcome: outcome)
    }

    /// 浮窗:恰好一件在等就出那一件的按钮;多件只写件数,去卡上处理;归 0 时直接交回空闲,放行、拒绝、超时、停止都一样
    /// (按钮消失、任务小窗接着跑就是反馈,用户 2026-12-24 定)。别的来源在说话就接着显示它的:
    /// 浮窗上谁先显示由 `StatusArbiter` 按来源排(放行排最前)
    private func panelChanged() {
        guard let status else { return }
        switch pending.count {
        case 0:
            status.gateChoices = nil
            guard panelShowsApprovals else { return }
            panelShowsApprovals = false
            status.show(.idle)
        case 1:
            let only = pending[0]
            let answering: (Approval) -> @MainActor () -> Void = { [weak self] decision in
                { _ = self?.answer(requestID: only.requestID, decision: decision, from: .mac) }
            }
            // 范围说明跟着按钮一起交给浮窗:浮窗上显示的是整条命令,记住的可能只是命令头
            status.gateChoices = GateChoices(
                deny: answering(.denied),
                always: only.alwaysScope.map { GateAlwaysOption(scope: $0, choose: answering(.always)) },
                conversation: GateAlwaysOption(scope: only.conversationScope, choose: answering(.session)),
                approve: only.offersOnce ? answering(.allowed) : nil)
            status.show(.awaitingApproval(.one(reason: only.reason)))
            panelShowsApprovals = true
        default:
            status.gateChoices = nil
            status.show(.awaitingApproval(.several(count: waitingCount)))
            panelShowsApprovals = true
        }
    }
}

/// 一次运行的放行:转给 TaskCardApprover,前后各回调一次。
private struct TaskApproval: Approving {
    let center: TaskCardApprover
    let taskID: String
    let yields: @MainActor () -> Bool
    let onPending: @MainActor () -> Void
    let onSettled: @MainActor (Bool) -> Void

    func approve(_ request: ApprovalRequest) async -> Approval {
        await onPending()
        let decision = await center.ask(taskID, request, yields: yields)
        await onSettled(decision == .allowed || decision == .session || decision == .always)
        return decision
    }
}

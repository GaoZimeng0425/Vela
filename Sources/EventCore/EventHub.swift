import Foundation

/// 事件中心(ADR-0015 / ADR-0023 第 4 条):去重 → 盖章 → 一次事务落日志库(事件 + 投递)→ 叫醒目标节点。
/// 不解释事件语义,不认识任何节点是什么;无人接的事件只记录、不唤醒。
/// 投递不丢:节点没取走的记录一直在日志库里等(ADR-0023 第 10 节)。
///
/// 引用环:hub → links → 取件任务 → NodeRunner → hub。节点接着时 hub 不会释放,
/// 要放下 hub 先 disconnect 全部节点(进程内常驻,组装根一般不放)。
public actor EventHub {
    /// 问题回调:错误(没能落盘等)与警告(声明外产出、节点处理出错等)都经它交给组装根
    public typealias ProblemHandler = @Sendable (EventCoreProblem) -> Void
    /// 落库之前改写一条外部事件(只改文字,不改编号与类型)
    public typealias Preparing = @Sendable (SourceEvent) async -> SourceEvent

    /// 每个节点一次读出的投递条数上限(取完再读下一批)
    static let batchSize = 64

    private struct NodeLink {
        let wake: AsyncStream<Void>.Continuation
        let task: Task<Void, Never>
    }

    /// 日志库。nil 表示日志库不可用(打不开,由 init(unavailable:) 构造):此时一切事件拒收、
    /// 节点接不上(没落盘就不投递),原因见 unavailableReason。
    public let store: EventStore?
    /// 日志库打不开的原因(store 为 nil 时有值)
    public let unavailableReason: String?
    public private(set) var routes: RouteTable
    private let onProblem: ProblemHandler
    private var links: [String: NodeLink] = [:]
    /// 外部事件落库之前先过的一道(装配根给:把密钥换成引用,ADR-0040);节点产出的不过——那些字来自模型,本来就是引用
    private let preparing: Preparing?
    /// 每一路排在最后的那条外部事件:同一路后到的等它落了库再轮到,先后不会因为谁准备得快而颠倒;
    /// 各路互不相等,一路上的大段正文不拖住别人的话
    private var lastIntake: [String: Task<IntakeOutcome, Never>] = [:]

    public init(store: EventStore, routes: RouteTable = .empty, onProblem: @escaping ProblemHandler = { _ in },
                preparing: Preparing? = nil) {
        self.preparing = preparing
        self.store = store
        self.unavailableReason = nil
        self.routes = routes
        self.onProblem = onProblem
    }

    /// 日志库打不开时的 hub:照常构造,但所有事件拒收并报错,节点接不上——
    /// 不拿内存库兜底,业务节点永远不会收到没落盘的事件。
    public init(unavailable reason: String, routes: RouteTable = .empty, onProblem: @escaping ProblemHandler = { _ in }) {
        self.preparing = nil
        self.store = nil
        self.unavailableReason = reason
        self.routes = routes
        self.onProblem = onProblem
    }

    /// 换路由表(热重载后由组装根调);只影响之后收到的事件
    public func install(_ table: RouteTable) {
        routes = table
    }

    // MARK: - 入口

    /// 外部入口:只给事件源与组装根用(节点只有产出句柄)。
    /// 返回盖过章的事件;重复、被拒或没能落盘返回 nil(没落盘的不派发、不占序号,来源可重发)。
    /// 要分清重复与拒收的来源用 `submit`。
    /// `parent`:接在哪条事件后面。只给组装根用——替没收尾的一步补一条结果(重启后补发的失败,ADR-0024 4.6 第 6 条),
    /// 根序号继承它、深度 +1,和当时经产出句柄交回的一样;不给 = 入口事件,自成一条链
    @discardableResult
    public func receive(_ event: SourceEvent, from source: String, after parent: SubscriberEvent? = nil) async -> SubscriberEvent? {
        await submit(event, from: source, after: parent).recorded
    }

    /// 外部入口,结果分三种:写进了、重复、拒收(行为与 receive 相同,只是不把后两种混成 nil)。
    /// `lane`:排哪一路,不给就按来源;几个发送方共用一个来源时(插件)按发送方分
    @discardableResult
    public func submit(_ event: SourceEvent, from source: String, after parent: SubscriberEvent? = nil,
                       lane: String? = nil) async -> IntakeOutcome {
        guard let preparing else { return take(event, from: source, after: parent) }
        let key = lane ?? source
        let previous = lastIntake[key]
        let intake = Task {
            _ = await previous?.value
            return take(await preparing(event), from: source, after: parent)
        }
        lastIntake[key] = intake
        return await intake.value
    }

    private func take(_ event: SourceEvent, from source: String, after parent: SubscriberEvent?) -> IntakeOutcome {
        guard admitsInput(event, from: source) else { return .refused }
        if routes.declares(node: source, produces: event.type) == false {
            report(.warning("入口 \(source) 交来的「\(event.type)」不在它声明的 produces 里,已拒收(id \(event.id))", area: .intake))
            return .refused
        }
        return record(event, source: source, after: parent)
    }

    /// 重新拿回一次投递的产出句柄:重启后接着处理上次进程收下、还没读的输入时用(句柄随上一个进程没了,
    /// 那条事件还在日志库里,深度与根序号照它算)。那条事件读不出(已清、读不出)为 nil
    public func deliveryHandle(node: String, eventSeq: Int) async -> EmitHandle? {
        guard let store, let event = try? store.events(in: eventSeq...eventSeq).events.first else { return nil }
        return EmitHandle(nodeID: node, event: event, hub: self)
    }

    /// 产出句柄交回的事件:深度 +1、根序号继承、来源 = 节点;类型须在节点声明的 produces 之内
    func emit(_ event: SourceEvent, from node: String, parent: SubscriberEvent) -> SubscriberEvent? {
        submitProduced(event, from: node, parent: parent).recorded
    }

    /// 读不出投递记录时当投了:宁可多等一条,不把发出去的说成没发
    func wasRouted(seq: Int, to node: String) -> Bool {
        guard let deliveries = try? store?.deliveries(for: node, fromSeq: seq) else { return true }
        return deliveries.first?.seq == seq
    }

    /// 同 emit,结果分三种(EmitHandle.submit 用)
    func submitProduced(_ event: SourceEvent, from node: String, parent: SubscriberEvent) -> IntakeOutcome {
        guard admitsInput(event, from: node) else { return .refused }
        guard routes.declares(node: node, produces: event.type) == true else {
            let reason = routes.nodes[node] == nil ? "节点 \(node) 没有在路由表里声明" : "不在节点 \(node) 声明的 produces 里"
            report(.warning("节点 \(node) 产出的「\(event.type)」没有收下:\(reason)(id \(event.id),触发事件 #\(parent.seq))", area: .intake))
            return .refused
        }
        return record(event, source: node, after: parent)
    }

    /// 信任边界(ADR-0023 第 7 条):input.* 只收 voice、keyboard 交来的;入口与产出句柄两条路都查,
    /// 拒收 = 报错、不写库、不占序号
    private func admitsInput(_ event: SourceEvent, from source: String) -> Bool {
        guard RouteValidator.isTrustedInput(type: event.type, source: source) else {
            report(.error("来源 \(source) 交来的「\(event.type)」已拒收:input.* 只能来自 voice、keyboard(id \(event.id))",
                          area: .intake))
            return false
        }
        return true
    }

    /// 深度与根序号只在这里推算:接在 `parent` 后面的深度 +1、根序号继承,没有 `parent` 的自己是根
    private func record(_ event: SourceEvent, source: String, after parent: SubscriberEvent?) -> IntakeOutcome {
        guard let store else {
            report(.error("事件日志打不开,事件不会被处理(来源 \(source),类型 \(event.type)):\(unavailableReason ?? "")",
                          area: .storage))
            return .refused
        }
        let targets = routes.targets(forType: event.type, source: source)
        let stamped: SubscriberEvent?
        do {
            stamped = try store.append(event, source: source, hops: parent.map { $0.hops + 1 } ?? 0, rootSeq: parent?.rootSeq,
                                       recordedAt: Date().timeIntervalSince1970, targets: targets)
        } catch {
            report(.error("事件没能写进日志库,没有投递(来源 \(source),类型 \(event.type),id \(event.id)):\(error)",
                          area: .storage))
            return .refused
        }
        guard let stamped else { return .duplicate } // 重复:来源重发直接丢弃
        for node in targets { links[node]?.wake.yield() }
        return .recorded(stamped)
    }

    /// 注册并启动一个事件源:它交出的事件一律盖上它的 id 作为来源。
    public func attach(_ source: Source) async {
        let sourceID = source.id
        await source.start(emitting: { [weak self] event in
            await self?.receive(event, from: sourceID)
        })
    }

    // MARK: - 节点

    /// 接上一个节点:起它自己的取件循环,串行处理它的投递。同 id 再接替换旧的——
    /// 新循环先等旧循环结束(正在处理的那条交完或因取消放弃)再开始取,同一节点任何时刻至多处理一条。
    /// 日志库打不开时接不上(报错)。
    /// onReplayEnded:只对 .replay 有用——重放那一遍结束时调一次,正常走完是 .finished;
    /// 中途停下(读投递记录失败、投递状态写不进、被断开取消)或根本没接上是 .interrupted。之后照常接着取待取的。
    /// 「恰好一次」的前提是节点的 handle 会结束:handle 一直不返回(且不理会取消),这一遍就一直没结束、不回报。
    /// 回调总在后台任务里调(接上与没接上两条路径一样),不在 connect 的调用栈上;回调里不要做重活,
    /// 它占着的是这个节点的取件循环——要等结果的一方自己接过去再做。
    public func connect(_ node: any EventNode, start: DeliveryStart = .resume,
                        onReplayEnded: (@Sendable (ReplayEnding) -> Void)? = nil) {
        guard let store else {
            report(.error("事件日志打不开,节点 \(node.id) 接不上:\(unavailableReason ?? "")", area: .storage))
            if let onReplayEnded { Task.detached { onReplayEnded(.interrupted) } }
            return
        }
        let previous = links[node.id]?.task
        disconnect(node.id)
        let (stream, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let runner = NodeRunner(node: node, store: store, hub: self, onProblem: onProblem)
        let task = Task.detached {
            await previous?.value
            await runner.run(start: start, wakes: stream, onReplayEnded: onReplayEnded)
        }
        links[node.id] = NodeLink(wake: wake, task: task)
        wake.yield() // 接上就先取一次:上次没取走的在等它
    }

    /// 断开:停取件循环;正在处理的那条若因此被取消,保持「待取」
    public func disconnect(_ nodeID: String) {
        guard let link = links.removeValue(forKey: nodeID) else { return }
        link.wake.finish()
        link.task.cancel()
    }

    /// 已接上的节点 id(观测与测试用)
    public var connectedNodes: [String] { links.keys.sorted() }

    private func report(_ problem: EventCoreProblem) {
        onProblem(problem)
    }
}

/// 一个节点的取件循环。叫醒只是信号:每次醒来把自己全部「待取」取完,信号丢了也不丢事件。
struct NodeRunner: Sendable {
    let node: any EventNode
    let store: EventStore
    let hub: EventHub
    let onProblem: EventHub.ProblemHandler

    func run(start: DeliveryStart, wakes: AsyncStream<Void>, onReplayEnded: (@Sendable (ReplayEnding) -> Void)? = nil) async {
        if case .replay(let from) = start {
            let finished = await pass(fromSeq: from, onlyPending: false)
            onReplayEnded?(finished ? .finished : .interrupted)
        }
        for await _ in wakes {
            guard !Task.isCancelled else { return }
            await pass(fromSeq: 0, onlyPending: true)
        }
    }

    /// 从 fromSeq 起按序逐批交给节点。只取待取时,每批处理完的都已不再待取,下一批从头查即可;
    /// 重放时游标往后推。返回 true = 取到没有为止(走完了);false = 中途停下(出错或被取消)。
    @discardableResult
    private func pass(fromSeq: Int, onlyPending: Bool) async -> Bool {
        var next = fromSeq
        while !Task.isCancelled {
            let batch: [(delivery: Delivery, event: Result<SubscriberEvent, UnreadableEventError>)]
            do {
                batch = try store.deliveryBatch(for: node.id, fromSeq: next, onlyPending: onlyPending,
                                                limit: EventHub.batchSize)
            } catch {
                onProblem(.error("节点 \(node.id) 读投递记录失败,等下次叫醒再取:\(error)", area: .storage))
                return false
            }
            guard let last = batch.last else { return true }
            for item in batch {
                // 逐条交付前查取消:重连时旧循环交完手上那条就停,不再接着交同批后面的
                guard !Task.isCancelled else { return false }
                guard await deliver(item.delivery, item.event) else { return false }
            }
            next = last.delivery.seq + 1
        }
        return false
    }

    /// 交一条;返回 false = 该停下(被取消或日志库写不进)。
    /// 只给原本「待取」的记状态;重放重交的已取 / 出错记录不改写状态与原因(历史不被重放改写)。
    private func deliver(_ delivery: Delivery, _ event: Result<SubscriberEvent, UnreadableEventError>) async -> Bool {
        let outcome: Result<Void, Error>
        switch event {
        case .failure(let unreadable):
            onProblem(.error("节点 \(node.id) 的第 \(delivery.seq) 条投递读不出,已跳过:\(unreadable.reason)", area: .node))
            outcome = .failure(unreadable)
        case .success(let event):
            do {
                try await node.handle(event, emit: EmitHandle(nodeID: node.id, event: event, hub: hub))
                outcome = .success(())
            } catch {
                if Task.isCancelled { return false } // 断开时被取消:不记,仍是待取
                onProblem(.warning("节点 \(node.id) 处理第 \(delivery.seq) 条(\(event.type))出错,已跳过:\(error)", area: .node))
                outcome = .failure(error)
            }
        }
        guard delivery.state == .pending else { return true }
        do {
            switch outcome {
            case .success: try store.markTaken(node: node.id, seq: delivery.seq)
            case .failure(let error):
                let reason = (error as? UnreadableEventError)?.reason ?? "\(error)"
                try store.markFailed(node: node.id, seq: delivery.seq, reason: reason)
            }
            return true
        } catch {
            onProblem(.error("节点 \(node.id) 第 \(delivery.seq) 条的投递状态没能写进日志库,等下次叫醒再取:\(error)",
                             area: .storage))
            return false
        }
    }
}

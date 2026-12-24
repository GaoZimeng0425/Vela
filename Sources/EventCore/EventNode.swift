import Foundation

/// 节点(ADR-0023 第 1 条):有入口有出口的插件。只认识事件,不认识别的节点。
/// 节点适配器在组装层实现;业务模块不 import EventCore。
public protocol EventNode: Sendable {
    /// 路由表里的节点 id(如 voice / keyboard / main / board)
    var id: String { get }
    /// 处理一条投递。返回 = 已把这条事件接到手里(记「已取」);抛错 = 记「出错」带原因,接着取下一条。
    /// 处理期间产出的事件只能经 emit 交回——节点拿不到 EventHub.receive。
    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws
}

/// 节点接上时从哪取(ADR-0023 第 10 节第 4 条)
public enum DeliveryStart: Sendable, Equatable {
    /// 接着取:取该节点全部「待取」的记录,按 seq 升序。处理位置(cursor)只记录走到哪,
    /// 不用来过滤——待取的记录总在 cursor 之后或就是没取走的那几条
    case resume
    /// 重放:先把 seq ≥ from 的全部投递(不论取没取过)按序重交一遍,再接着取「待取」。
    /// 只给「状态从头算」的节点用(如看板从 0 起)
    case replay(from: Int)
}

/// 重放那一遍怎么结束的(connect 的 onReplayEnded 回报)
public enum ReplayEnding: Sendable, Equatable {
    /// 起点之后的投递全部重交了一遍
    case finished
    /// 中途停下:读投递记录失败、投递状态写不进、被断开取消,或日志库打不开根本没接上
    case interrupted
}

/// 产出句柄(ADR-0023 第 5 条):绑定一次投递(节点 + 被投递的事件)。
/// 经它交回的事件:来源 = 该节点、深度 = 被投递事件 + 1、根序号继承;类型须在节点声明的 produces 之内。
/// 句柄不过期:几分钟后再产出,仍按原事件算。
public struct EmitHandle: Sendable {
    public let nodeID: String
    /// 这次投递的事件
    public let event: SubscriberEvent
    private let hub: EventHub

    init(nodeID: String, event: SubscriberEvent, hub: EventHub) {
        self.nodeID = nodeID
        self.event = event
        self.hub = hub
    }

    /// 路由表让不让本节点把这类事件送到 `target`:声明了产出,且有路由投到它(用户的表可能没写)
    public func canDeliver(type: String, to target: String) async -> Bool {
        let routes = await hub.routes
        return routes.declares(node: nodeID, produces: type) == true && routes.targets(forType: type, source: nodeID).contains(target)
    }

    /// `source` 发的这类事件会不会投到 `target`(问的是别人的产出能不能回到自己这里)
    public func delivers(type: String, from source: String, to target: String) async -> Bool {
        await hub.routes.targets(forType: type, source: source).contains(target)
    }

    /// 交出去的这条记下的投递里有没有 `target`(投给谁在落库那一刻按路由定;`canDeliver` 之后路由表换了就可能没有)
    public func wasRouted(_ sent: SubscriberEvent, to target: String) async -> Bool {
        await hub.wasRouted(seq: sent.seq, to: target)
    }

    /// 本节点交不了这一条(声明刚被换掉、或本来就发不了这类)时,以 `source` 的名义接在 `parent`(不给 = 本次投递的事件)后面补上
    @discardableResult
    public func receive(_ event: SourceEvent, from source: String, after parent: SubscriberEvent? = nil) async -> SubscriberEvent? {
        await hub.receive(event, from: source, after: parent ?? self.event)
    }

    /// 交回一条产出事件;被拒(声明外类型)、重复或没能落盘返回 nil
    @discardableResult
    public func emit(_ produced: SourceEvent) async -> SubscriberEvent? {
        await hub.emit(produced, from: nodeID, parent: event)
    }

    /// 交回一条产出事件,结果分三种(与 EventHub.submit 同义):写进了、重复、拒收
    @discardableResult
    public func submit(_ produced: SourceEvent) async -> IntakeOutcome {
        await hub.submitProduced(produced, from: nodeID, parent: event)
    }
}

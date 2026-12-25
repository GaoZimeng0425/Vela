import Foundation
import RemoteBridgeProto

/// RemoteBridge 自己的放行决定:拒绝 / 放行 / 始终允许 / 本次一直同意。放行中心那份决定在 AgentCore,
/// RemoteBridge 不依赖任何 Vela 模块(ADR-0036 第 3.1 节),由组装根的适配器负责换
public enum RemoteApprovalDecision: Sendable, Equatable {
    case deny
    case allow
    case always
    /// 本次一直同意:这场对话里同类的都不再问
    case conversation
}

/// 按请求编号答一次的结果(语义照契约 `Answer` 的几种收场)
public enum RemoteAnswerOutcome: Sendable, Equatable {
    /// 生效:这次放行按这个决定收场
    case answered
    /// 请求已结束(别处先答了、超时、运行被停)或编号不认识:不生效
    case notPending
    /// 答的是「始终允许」而这张卡没有可记的范围;请求仍挂着
    case alwaysNotOffered
    /// 答的是「本次一直同意」而这张卡没有给范围;请求仍挂着
    case conversationNotOffered
}

/// 放行流的一条增量:新挂出一张(pending)或一张结束(resolved),带日志序号(升序、连续)
public struct RemoteApprovalEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case pending(Vela_Remote_V1_ApprovalRequest)
        case resolved(Vela_Remote_V1_ApprovalResolved)
    }

    public let sequence: UInt64
    public let kind: Kind

    public init(sequence: UInt64, kind: Kind) {
        self.sequence = sequence
        self.kind = kind
    }
}

/// 此刻的整份(首条快照):此刻在等的全部,按挂出先后,附日志此刻派到的序号——
/// 客户端拿它当位置,之后的增量从比它新的开始要
public struct RemoteApprovalSnapshot: Sendable, Equatable {
    /// 此刻在等的,按挂出先后
    public var pending: [Vela_Remote_V1_ApprovalRequest]
    /// 日志此刻派到的序号(最新一条事件的序号;一条都还没发过是 0)
    public var sequence: UInt64

    public init(pending: [Vela_Remote_V1_ApprovalRequest], sequence: UInt64) {
        self.pending = pending
        self.sequence = sequence
    }
}

/// 放行服务的数据源(ADR-0036 第 3.1 节:RemoteBridge 不依赖任何 Vela 模块,具体实现由组装根适配)。
/// 挂出与结束记成带递增序号的事件日志(适配器自己维护,有上限),推流按每条流自己的位置取增量;
/// 回答按请求编号转给放行中心,先到者生效。
@MainActor
public protocol RemoteApprovalSource: AnyObject {
    /// 此刻的整份:在等的全部(按挂出先后)与日志序号
    func snapshot() -> RemoteApprovalSnapshot

    /// 比这个序号新的事件(升序)。日志已经翻出去、给不出完整的增量(缺了中间某段)时回 nil——
    /// 服务据此让流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开拿首份整份。
    /// 客户端已追平(没有比它新的)回空数组
    func events(after sequence: UInt64) -> [RemoteApprovalEvent]?

    /// 挂出或结束时叫一次。没流打开时服务不订阅,不叫
    var onChange: (@MainActor () -> Void)? { get set }

    /// 按请求编号答一次(先到者生效;这是手机那一侧的口)
    func answer(requestID: String, decision: RemoteApprovalDecision) -> RemoteAnswerOutcome
}
